import Foundation

enum KodeckVideo {
    static let width = 320
    static let height = 240
    static let byteCount = width * height * 2

    static func rgba(_ rgb565: Data) -> Data? {
        guard rgb565.count == byteCount else { return nil }
        var rgba = Data(count: width * height * 4)
        rgb565.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
            rgba.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                for i in 0..<(width * height) {
                    let p = UInt16(src[i * 2]) | (UInt16(src[i * 2 + 1]) << 8)
                    let r = UInt8((p >> 11) & 31), g = UInt8((p >> 5) & 63), b = UInt8(p & 31)
                    dst[i * 4] = (r << 3) | (r >> 2)
                    dst[i * 4 + 1] = (g << 2) | (g >> 4)
                    dst[i * 4 + 2] = (b << 3) | (b >> 2)
                    dst[i * 4 + 3] = 255
                }
            }
        }
        return rgba
    }
}

struct KodeckFrameSample {
    let changedFrame: Data?
    let guestCommits: UInt64
}

/// One owned snapshot, newest wins. The native caller is inside the guest RGB
/// commit, so its pointer is valid only until offer() returns. Never read or
/// retain a pointer into guest VRAM on the display thread.
final class KodeckFrameMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var latest: Data?
    private var lastTaken: Data?
    private var commits: UInt64 = 0

    var hasVisibleFrame: Bool {
        lock.lock()
        defer { lock.unlock() }
        return latest != nil
    }

    func offer(_ bytes: UnsafePointer<UInt8>, count: Int) {
        guard count == KodeckVideo.byteCount else { return }
        let snapshot = Data(bytes: bytes, count: count)
        lock.lock()
        defer { lock.unlock() }
        commits &+= 1
        // Ignore initial blank frames, but present a deliberate black frame
        // after the first visible frame. All valid commits still count as FPS.
        guard latest != nil || snapshot.contains(where: { $0 != 0 }) else { return }
        latest = snapshot
    }

    func take() -> KodeckFrameSample {
        lock.lock()
        defer { lock.unlock() }
        let changed = latest == lastTaken ? nil : latest
        if changed != nil { lastTaken = latest }
        return KodeckFrameSample(changedFrame: changed, guestCommits: commits)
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
