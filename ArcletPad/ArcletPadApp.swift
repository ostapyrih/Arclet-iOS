import Combine
import SwiftUI
import CoreGraphics
#if canImport(ArcletQemu)
import ArcletQemu
import CryptoKit
import Darwin
#endif

/// The engine supplies guest UART bytes and RGB565 frames in its own process.
/// The iOS app must embed the interpreter before this view can boot a guest.
@MainActor protocol KodeckEngine: AnyObject {
    var onFrame: ((Data) -> Void)? { get set }
    var onFailure: ((String) -> Void)? { get set }
    func writeUART(_ bytes: [UInt8])
    func pause()
    func resume()
    func takeFrame() -> Data?
}

@MainActor final class KodeckPanel: ObservableObject {
    @Published private(set) var image: CGImage?
    @Published private(set) var held: Set<KodeckKey> = []
    @Published private(set) var status = "Emulator core not linked"
    private var input = KodeckInput()
    private var engine: KodeckEngine?

    func connect(_ engine: KodeckEngine) {
        if self.engine === engine { return }
        clear()
        self.engine?.pause()
        self.engine = engine
        status = "Preparing Arclet OS. First-time ROM setup may need internet."
        engine.onFrame = { [weak self] data in self?.draw(data) }
        engine.onFailure = { [weak self] error in self?.status = error }
    }
    func set(_ key: KodeckKey, down: Bool) {
        let wasDown = input.keys.contains(key)
        input.set(key, down: down)
        held = input.keys
        if down && !wasDown { engine?.writeUART([key.rawValue]) }
    }
    func move(x: Double, y: Double) {
        let old = input.keys
        input.move(x: x, y: y)
        held = input.keys
        let added = input.keys.subtracting(old).map { $0.rawValue }.sorted()
        if !added.isEmpty { engine?.writeUART(added) }
    }
    func pulse() {
        if let frame = engine?.takeFrame() { draw(frame) }
        let bytes = input.pulse
        if !bytes.isEmpty { engine?.writeUART(bytes) }
    }
    func clear() { input.cancel(); held = [] }
    func active(_ on: Bool) {
        if on { engine?.resume() }
        else { clear(); engine?.pause() }
    }
    func startEmbeddedGuest() {
        #if canImport(ArcletQemu)
        connect(EmbeddedKodeckEngine.shared)
        #endif
    }
    private func draw(_ bytes: Data) {
        guard let rgba = KodeckVideo.rgba(bytes),
              let provider = CGDataProvider(data: rgba as CFData),
              let frame = CGImage(width: KodeckVideo.width, height: KodeckVideo.height,
                  bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: KodeckVideo.width * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return }
        image = frame
    }
}

@main struct ArcletPadApp: App {
    var body: some Scene { WindowGroup { ConsoleView() } }
}

struct ConsoleView: View {
    @StateObject private var panel = KodeckPanel()
    @Environment(\.scenePhase) private var phase
    private let tick = Timer.publish(every: 0.065, on: .main, in: .common).autoconnect()
    private let mint = Color(red: 0.65, green: 0.9, blue: 0.66)

    var body: some View {
        GeometryReader { frame in
            let side = min(138, max(100, frame.size.width * 0.205))
            VStack(spacing: 8) {
                HStack {
                    key(.shoulderL, "L", width: 52)
                    Spacer()
                    Text("ARCLET  /  KODECK").font(.system(.caption, design: .monospaced).weight(.bold))
                        .foregroundColor(mint)
                    Spacer()
                    key(.shoulderR, "R", width: 52)
                }
                HStack(spacing: 10) {
                    stick.frame(width: side, height: side)
                    screen
                    diamond.frame(width: side, height: side)
                }.frame(maxHeight: .infinity)
                key(.home, "HOME", width: 78)
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
        }
        .background(Color(red: 0.06, green: 0.09, blue: 0.12).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear { panel.startEmbeddedGuest(); panel.active(phase == .active) }
        .onReceive(tick) { _ in if phase == .active { panel.pulse() } }
        .onChange(of: phase) { panel.active($0 == .active) }
        .onDisappear { panel.active(false) }
    }

    private var screen: some View {
        GeometryReader { g in
            let width = min(g.size.width, g.size.height * 4 / 3)
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.black)
                if let image = panel.image {
                    Image(decorative: image, scale: 1).resizable().interpolation(.none)
                } else {
                    Text(panel.status).font(.system(.caption2, design: .monospaced))
                        .multilineTextAlignment(.center).foregroundColor(.secondary).padding(5)
                }
            }.frame(width: width, height: width * 3 / 4)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .position(x: g.size.width / 2, y: g.size.height / 2)
        }.accessibilityLabel("Kodeck display")
    }
    private var stick: some View {
        GeometryReader { g in
            let center = g.size.width / 2
            let active = panel.held.contains(.stickLeft) || panel.held.contains(.stickRight)
                || panel.held.contains(.stickUp) || panel.held.contains(.stickDown)
            ZStack {
                Circle().fill(Color.white.opacity(0.06))
                Circle().strokeBorder(mint.opacity(0.36), lineWidth: 1)
                Circle().fill(active ? mint.opacity(0.55) : Color.white.opacity(0.18))
                    .frame(width: 40, height: 40)
                    .offset(x: panel.held.contains(.stickLeft) ? -20 : (panel.held.contains(.stickRight) ? 20 : 0),
                            y: panel.held.contains(.stickUp) ? -20 : (panel.held.contains(.stickDown) ? 20 : 0))
            }.contentShape(Circle()).gesture(DragGesture(minimumDistance: 0)
                .onChanged { panel.move(x: ($0.location.x - center) / center,
                                         y: ($0.location.y - center) / center) }
                .onEnded { _ in panel.move(x: 0, y: 0) })
        }.accessibilityLabel("Left stick")
    }
    private var diamond: some View {
        GeometryReader { g in
            let half = g.size.width / 2
            let d = g.size.width * 0.29
            key(.y, "Y", width: d).position(x: half, y: half - d)
            key(.x, "X", width: d).position(x: half - d, y: half)
            key(.b, "B", width: d).position(x: half + d, y: half)
            key(.a, "A", width: d).position(x: half, y: half + d)
        }
    }
    private func key(_ key: KodeckKey, _ label: String, width: CGFloat) -> some View {
        Text(label).font(.system(.footnote, design: .monospaced).weight(.bold))
            .frame(width: width, height: width > 45 ? 27 : width)
            .foregroundColor(panel.held.contains(key) ? .black : mint)
            .background(Capsule().fill(panel.held.contains(key) ? mint : Color.white.opacity(0.1)))
            .overlay(Capsule().strokeBorder(mint.opacity(0.32), lineWidth: 1))
            .contentShape(Capsule())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { _ in panel.set(key, down: true) }
                .onEnded { _ in panel.set(key, down: false) })
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                panel.set(key, down: true)
                panel.set(key, down: false)
            }
    }
}

#if canImport(ArcletQemu)
private final class FrameMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var frame: Data?
    func offer(_ bytes: UnsafePointer<UInt8>, count: Int) {
        guard count == KodeckVideo.width * KodeckVideo.height * 2 else { return }
        let copy = Data(bytes: bytes, count: count)
        lock.lock()
        frame = copy
        lock.unlock()
    }
    func take() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let value = frame
        frame = nil
        return value
    }
}

private func receiveGuestFrame(_ bytes: UnsafePointer<UInt8>?, _ count: Int,
                               _ context: UnsafeMutableRawPointer?) {
    guard let bytes, let context else { return }
    Unmanaged<FrameMailbox>.fromOpaque(context).takeUnretainedValue().offer(bytes, count: count)
}

@MainActor private final class EmbeddedKodeckEngine: KodeckEngine {
    static let shared = EmbeddedKodeckEngine()
    private let mailbox = FrameMailbox()
    private var started = false
    var onFrame: ((Data) -> Void)?
    var onFailure: ((String) -> Void)?

    func takeFrame() -> Data? { mailbox.take() }
    func writeUART(_ bytes: [UInt8]) {
        guard started else { return }
        bytes.withUnsafeBufferPointer { _ = arclet_qemu_uart($0.baseAddress, $0.count) }
    }
    func pause() { if started { arclet_qemu_pause(1) } }
    func resume() {
        arclet_qemu_pause(0)
        guard !started else { return }
        started = true
        let box = mailbox
        let queue = DispatchQueue(label: "io.arclet.guest", qos: .userInitiated)
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let arguments = try await Self.guestArguments()
                queue.async { [weak self] in
                    let message: String
                    do {
                        let result = try Self.runGuest(arguments, mailbox: box)
                        message = "Arclet stopped (\(result)). Reopen the app to start again."
                    } catch {
                        message = "Could not start Arclet: \(error.localizedDescription). Reopen to retry."
                    }
                    DispatchQueue.main.async { self?.onFailure?(message) }
                }
            } catch {
                let message = "Could not start Arclet: \(error.localizedDescription). Reopen to retry."
                DispatchQueue.main.async { self?.onFailure?(message) }
            }
        }
    }

    nonisolated private static func runGuest(_ arguments: [String], mailbox: FrameMailbox) throws -> Int32 {
        var argv = arguments.map { strdup($0) }
        guard argv.allSatisfy({ $0 != nil }) else {
            argv.forEach { free($0) }
            throw CocoaError(.fileReadUnknown)
        }
        let argc = Int32(argv.count)
        argv.append(nil)
        let ctx = Unmanaged.passRetained(mailbox)
        defer {
            ctx.release()
            argv.forEach { free($0) }
        }
        return argv.withUnsafeMutableBufferPointer {
            arclet_qemu_run(argc, $0.baseAddress, receiveGuestFrame, ctx.toOpaque())
        }
    }

    nonisolated private static func preparedROM(in directory: URL) async throws -> URL {
        let size = 393_216
        let digest = "b5c7090cc22efce51c1323cef31ca96fcd673a5b1d1b1017e219d393f2659913"
        let name = "esp32s3_rev0_rom"
        let source = URL(string: "https://raw.githubusercontent.com/espressif/qemu/7411393a2f61e6f0b05af00276d30780769e08390/pc-bios/esp32s3_rev0_rom.bin")!
        func valid(_ bytes: Data) -> Bool {
            bytes.count == size && SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == digest
        }
        func verifiedFile(_ file: URL) throws -> Bool {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            return valid(try handle.read(upToCount: size + 1) ?? Data())
        }
        if let bundled = Bundle.main.url(forResource: name, withExtension: "bin") {
            guard try verifiedFile(bundled) else { throw CocoaError(.fileReadCorruptFile) }
            return bundled
        }

        let cached = directory.appendingPathComponent(name).appendingPathExtension("bin")
        if (try? verifiedFile(cached)) == true { return cached }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (body, response) = try await session.bytes(from: source)
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200, http.url == source else {
            throw URLError(.badServerResponse)
        }

        var bytes = Data()
        bytes.reserveCapacity(size)
        for try await byte in body {
            guard bytes.count < size else { throw CocoaError(.fileReadCorruptFile) }
            bytes.append(byte)
        }
        guard valid(bytes) else { throw CocoaError(.fileReadCorruptFile) }
        try bytes.write(to: cached, options: .atomic)
        return cached
    }

    nonisolated private static func guestArguments() async throws -> [String] {
        let fm = FileManager.default
        let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                              appropriateFor: nil, create: true).appendingPathComponent("Kodeck", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        let flash = base.appendingPathComponent("flash.bin")
        let efuse = base.appendingPathComponent("efuse.bin")
        let flashBytes = 16 * 1024 * 1024
        if !fm.fileExists(atPath: flash.path) {
            guard let seed = Bundle.main.url(forResource: "kodeck-factory", withExtension: "bin") else {
                throw CocoaError(.fileNoSuchFile)
            }
            let length = try seed.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard (1...flashBytes).contains(length) else { throw CocoaError(.fileReadCorruptFile) }
            var image = try Data(contentsOf: seed)
            image.append(Data(repeating: 0xff, count: flashBytes - image.count))
            try image.write(to: flash, options: .atomic)
        }
        guard try flash.resourceValues(forKeys: [.fileSizeKey]).fileSize == flashBytes else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if !fm.fileExists(atPath: efuse.path) {
            var bytes = Data(repeating: 0, count: 1024)
            bytes[64] = 1 // Studio S3 ADC calibration fixture, not a physical device identity.
            try bytes.write(to: efuse, options: .atomic)
        }
        let rom = try await preparedROM(in: base)
        func escaped(_ url: URL) -> String { url.path.replacingOccurrences(of: ",", with: ",,") }
        return ["arclet-qemu", "-L", rom.deletingLastPathComponent().path,
                "-M", "esp32s3", "-m", "8M",
                "-global", "ssi_psram.is_octal=true",
                "-nic", "user,model=open_eth", "-display", "none", "-monitor", "none",
                "-chardev", "null,id=arclet_input", "-serial", "chardev:arclet_input",
                "-drive", "file=\(escaped(flash)),if=mtd,format=raw",
                "-drive", "file=\(escaped(efuse)),if=none,format=raw,id=efuse",
                "-global", "driver=nvram.esp32s3.efuse,property=drive,value=efuse",
                "-global", "driver=timer.esp32s3.timg,property=wdt_disable,value=true",
                "-device", "loader,addr=0x20030000,data=0x41430050,data-len=4", "-no-reboot"]
    }
}
#endif
