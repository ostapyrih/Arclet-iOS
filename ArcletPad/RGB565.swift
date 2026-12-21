import Foundation

enum KodeckVideo {
    static let width = 320
    static let height = 240
    static let byteCount = width * height * 2
}

enum KodeckFrameWorkQueue {
    // All pixel work and Metal submission share one serial worker. Guest input
    // and the host display clock never wait for it.
    static let shared = DispatchQueue(label: "com.ostapyrih.arclet.frame-preparation")
}

/// State guarded by one small lock. The worker closure receives an owned
/// snapshot; the queue never stores borrowed guest VRAM.
struct KodeckFrameSample: Sendable {
    let changedFrame: Data?
    let guestCommits: UInt64
}

final class KodeckFrameMailbox: @unchecked Sendable {
    typealias Schedule = @Sendable (@escaping @Sendable () -> Void) -> Void

    private struct Input {
        let generation: UInt64
        let rgb: Data
    }

    private let lock = NSLock()
    private let schedule: Schedule
    private var active = false
    private var awaitingReset = false
    private var generation: UInt64 = 0
    private var commits: UInt64 = 0
    private var scheduled = false
    private var pending: Input?
    private var lastPreparedInput: Data?
    private var ready: Data?
    private var sawVisibleFrame = false
    private var allowBlack = false

    init(schedule: Schedule? = nil) {
        if let schedule {
            self.schedule = schedule
        } else {
            self.schedule = { work in KodeckFrameWorkQueue.shared.async(execute: work) }
        }
    }

    /// The startup watchdog observes a distinct checked snapshot, not an arrival.
    var hasVisibleFrame: Bool {
        lock.lock()
        defer { lock.unlock() }
        return sawVisibleFrame
    }

    private func invalidateLocked(allowBlack: Bool) {
        generation &+= 1
        pending = nil
        ready = nil
        lastPreparedInput = nil
        sawVisibleFrame = false
        self.allowBlack = allowBlack
        // Do not clear scheduled here: an in-flight comparison may still be
        // finishing, and a second worker must never run beside it.
    }

    func setActive(_ active: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard self.active != active else { return }
        self.active = active
        // After a real frame has been visible, black may be a valid paused game
        // screen. Re-present the next committed snapshot after resuming.
        invalidateLocked(allowBlack: allowBlack || sawVisibleFrame)
    }

    func beginReset() {
        lock.lock()
        defer { lock.unlock() }
        awaitingReset = true
        invalidateLocked(allowBlack: false)
    }

    func cancelReset() {
        lock.lock()
        defer { lock.unlock() }
        awaitingReset = false
    }

    /// Called by QEMU at the actual reset, not just when it queues a request.
    func guestDidReset() {
        lock.lock()
        defer { lock.unlock() }
        awaitingReset = false
        invalidateLocked(allowBlack: false)
    }

    func offer(_ bytes: UnsafePointer<UInt8>, count: Int) {
        guard count == KodeckVideo.byteCount else { return }
        lock.lock()
        guard active && !awaitingReset else { lock.unlock(); return }
        commits &+= 1
        let ticket = commits
        let currentGeneration = generation
        lock.unlock()

        // This is the one mandatory copy made before returning to the native
        // completed-frame callback. The GPU never reads guest memory.
        let rgb = Data(bytes: bytes, count: count)
        lock.lock()
        guard active && !awaitingReset && currentGeneration == generation && ticket == commits else {
            lock.unlock()
            return
        }
        pending = Input(generation: currentGeneration, rgb: rgb)
        let start = !scheduled
        scheduled = true
        lock.unlock()
        if start { schedule { [weak self] in self?.drain() } }
    }

    private func next() -> (Input, previous: Data?, allowBlack: Bool)? {
        lock.lock()
        defer { lock.unlock() }
        guard let input = pending else {
            scheduled = false
            return nil
        }
        pending = nil
        return (input, lastPreparedInput, allowBlack)
    }

    private func drain() {
        guard let (input, previous, blackOK) = next() else { return }
        if previous != input.rgb && (blackOK || input.rgb.contains(where: { $0 != 0 })) {
            lock.lock()
            if input.generation == generation && active && !awaitingReset {
                lastPreparedInput = input.rgb
                ready = input.rgb
                sawVisibleFrame = true
                allowBlack = true
            }
            lock.unlock()
        }
        // Yield after one preparation to the same worker's pending draw ticket.
        // Producers can replace the one raw slot but cannot enqueue more tasks.
        lock.lock()
        let again = pending != nil
        if !again { scheduled = false }
        lock.unlock()
        if again { schedule { [weak self] in self?.drain() } }
    }

    /// Display only the latest distinct committed snapshot, once. Never
    /// compare or copy large pixel buffers on the display thread.
    func take() -> KodeckFrameSample {
        lock.lock()
        defer { lock.unlock() }
        let frame = ready
        ready = nil
        return KodeckFrameSample(changedFrame: frame, guestCommits: commits)
    }
}

/// Integer-pixel letterbox for nearest-neighbor sampling. Coordinates match
/// the render target: origin top-left, width/height measured in drawable pixels.
struct KodeckMetalViewport: Equatable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    static func fit(width: Int, height: Int) -> KodeckMetalViewport? {
        guard width > 0 && height > 0 else { return nil }
        let scale = min(Double(width) / Double(KodeckVideo.width),
                        Double(height) / Double(KodeckVideo.height))
        let w = min(width, max(1, Int((Double(KodeckVideo.width) * scale).rounded(.down))))
        let h = min(height, max(1, Int((Double(KodeckVideo.height) * scale).rounded(.down))))
        return KodeckMetalViewport(x: (width - w) / 2, y: (height - h) / 2, width: w, height: h)
    }
}

/// A slot may be written only between acquire() and the next submission.
/// GPU completion returns it. The renderer never waits for a slot on main.
final class KodeckMetalSlots: @unchecked Sendable {
    private let lock = NSLock()
    private var busy = [false, false]
    private var failed = false
    private var epoch: UInt64 = 0

    var hasFailed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return failed
    }

    func acquire() -> (slot: Int, epoch: UInt64)? {
        lock.lock()
        defer { lock.unlock() }
        guard !failed, let index = busy.firstIndex(of: false) else { return nil }
        busy[index] = true
        return (index, epoch)
    }

    func invalidate() {
        lock.lock()
        epoch &+= 1
        lock.unlock()
    }

    func isCurrent(_ ticket: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !failed && epoch == ticket
    }

    func complete(_ slot: Int, failed: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        precondition(busy.indices.contains(slot) && busy[slot])
        busy[slot] = false
        self.failed = self.failed || failed
    }
}

enum KodeckHostCPU {
    /// Share of one host core, for the entire app process. Parallel work can
    /// exceed 100%. This is neither guest utilization nor emulation speed.
    static func percent(start: Double?, end: Double?, wallSeconds: Double) -> Double? {
        guard let start, let end, wallSeconds.isFinite, wallSeconds > 0 else { return nil }
        let usage = (end - start) / wallSeconds * 100
        return usage.isFinite && usage >= 0 ? usage : nil
    }
}
