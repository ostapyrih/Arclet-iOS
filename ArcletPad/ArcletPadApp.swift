import Combine
import SwiftUI
import UIKit
import CoreGraphics
import QuartzCore
import Darwin
#if ARCLET_EMBEDDED_QEMU
import CryptoKit
#endif

/// The engine supplies guest UART bytes and RGB565 frames in its own process.
/// The iOS app must embed the interpreter before this view can boot a guest.
@MainActor protocol KodeckEngine: AnyObject {
    var onFailure: ((String) -> Void)? { get set }
    var onStatus: ((String) -> Void)? { get set }
    func writeUART(_ bytes: [UInt8])
    func setPhoneBattery(_ reading: KodeckPhoneBattery)
    func pause()
    func resume()
    var canRetrySetup: Bool { get }
    func retrySetup()
    func reset() -> Bool
    func takeFrame() -> KodeckFrameSample
}

@MainActor private final class KodeckDisplayLinkTarget: NSObject {
    weak var panel: KodeckPanel?

    init(_ panel: KodeckPanel) {
        self.panel = panel
        super.init()
    }

    @objc func tick(_ link: CADisplayLink) {
        guard let panel else { link.invalidate(); return }
        panel.refreshDisplay()
    }
}

struct KodeckPacingRates: Equatable {
    var guestCommits = 0.0
    var newImages = 0.0
    var displayTicks = 0.0
    var hostCPU: Double?

    var hostCPUText: String {
        hostCPU.map { String(format: "%.0f%%", $0) } ?? "n/a"
    }
}

private func appCPUSeconds() -> Double? {
    var usage = rusage()
    guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
    func seconds(_ time: timeval) -> Double {
        Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000
    }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

@MainActor final class KodeckPanel: ObservableObject {
    @Published private(set) var metalRenderer: KodeckMetalRenderer?
    @Published private(set) var metalError: String?
    @Published private(set) var hasPresentedMetalFrame = false
    private var latestMetalRGB: Data?
    private var pendingMetalFrame = false
    private var pendingMetalRedraw = false
    private var presentationEpoch: UInt64 = 0
    private var waitingForFirstMetalFrameSince: UInt64?
    @Published private(set) var held: Set<KodeckKey> = []
    @Published private(set) var thumb: CGPoint = .zero
    @Published private(set) var status = "Emulator core not linked"
    @Published private(set) var pacing = KodeckPacingRates()
    private var displayLink: CADisplayLink?
    private var displaySamples = 0
    private var displayTicks = 0
    private var guestCommitBaseline: UInt64?
    private var hostCPUBaseline: Double?
    private var displaySampleStart = DispatchTime.now().uptimeNanoseconds
    private var input = KodeckInput()
    private var phoneBattery = KodeckPhoneBattery.unavailable
    private var engine: KodeckEngine?

    init() {
        metalRenderer = KodeckMetalRenderer()
        if metalRenderer == nil {
            metalError = "Arclet needs Metal to display the console. Reopen Arclet or use a device that supports Metal."
        }
    }

    func connect(_ engine: KodeckEngine) {
        if self.engine === engine { return }
        let wasPresenting = displayLink != nil
        if wasPresenting {
            active(false)
        } else {
            clear()
            self.engine?.pause()
        }
        invalidatePresentation()
        self.engine = engine
        engine.setPhoneBattery(phoneBattery)
        status = "Waiting for Arclet to become active"
        engine.onFailure = { [weak self] error in self?.status = error }
        engine.onStatus = { [weak self] status in self?.status = status }
        if wasPresenting { active(true) }
    }
    func setPhoneBattery(_ reading: KodeckPhoneBattery) {
        guard reading != phoneBattery else { return }
        phoneBattery = reading
        engine?.setPhoneBattery(reading)
    }

    func updateControls(_ state: KodeckControlState) {
        if thumb != state.thumb { thumb = state.thumb }
        let keys = state.keys
        guard keys != input.keys else { return }
        let added = keys.subtracting(input.keys).map { $0.rawValue }.sorted()
        for key in input.keys.subtracting(keys) { input.set(key, down: false) }
        for key in keys.subtracting(input.keys) { input.set(key, down: true) }
        held = keys
        if !added.isEmpty { engine?.writeUART(added) }
    }

    func reset() -> Bool {
        guard engine?.reset() == true else { return false }
        clear()
        invalidatePresentation()
        return true
    }

    func activateButton(_ key: KodeckKey) {
        // VoiceOver activation sends one pulse without releasing other held controls.
        engine?.writeUART([key.rawValue])
    }

    func refreshDisplay() {
        guard let sample = engine?.takeFrame() else { return }
        displayTicks += 1
        if let rgb = sample.changedFrame {
            latestMetalRGB = rgb
            pendingMetalFrame = true
            if !hasPresentedMetalFrame && waitingForFirstMetalFrameSince == nil {
                waitingForFirstMetalFrameSince = DispatchTime.now().uptimeNanoseconds
            }
        }
        if let renderer = metalRenderer {
            let firstPresentStalled = waitingForFirstMetalFrameSince.map {
                DispatchTime.now().uptimeNanoseconds - $0 >= 3_000_000_000
            } ?? false
            if renderer.hasFailed || firstPresentStalled { failMetal() }
            else if let bytes = latestMetalRGB, pendingMetalFrame || pendingMetalRedraw || renderer.needsLayoutRedraw {
                let epoch = presentationEpoch
                let countFrame = pendingMetalFrame
                let first: (@MainActor @Sendable (Bool) -> Void)?
                if hasPresentedMetalFrame { first = nil }
                else {
                    first = { [weak self] visible in
                        guard let self, self.presentationEpoch == epoch else { return }
                        if visible {
                            self.hasPresentedMetalFrame = true
                            self.waitingForFirstMetalFrameSince = nil
                        } else if !self.hasPresentedMetalFrame {
                            self.pendingMetalRedraw = true
                        }
                    }
                }
                if renderer.schedule(bytes, firstPresentation: first, finished: { [weak self] result in
                    guard let self, self.presentationEpoch == epoch else { return }
                    switch result {
                    case .submitted:
                        // Resizing an unchanged image is not a new-image event.
                        if countFrame { self.displaySamples += 1 }
                    case .busy:
                        if countFrame { self.pendingMetalFrame = true }
                        else { self.pendingMetalRedraw = true }
                    case .unavailable:
                        self.failMetal()
                    }
                }) {
                    pendingMetalFrame = false
                    pendingMetalRedraw = false
                }
            }
        }
        let t = DispatchTime.now().uptimeNanoseconds
        if guestCommitBaseline == nil { guestCommitBaseline = sample.guestCommits }
        let elapsed = t - displaySampleStart
        if elapsed >= 1_000_000_000 {
            let frequency = 1_000_000_000 / Double(elapsed)
            let guest = sample.guestCommits &- (guestCommitBaseline ?? sample.guestCommits)
            let cpu = appCPUSeconds()
            let rate = KodeckPacingRates(guestCommits: Double(guest) * frequency,
                                         newImages: Double(displaySamples) * frequency,
                                         displayTicks: Double(displayTicks) * frequency,
                                         hostCPU: KodeckHostCPU.percent(start: hostCPUBaseline, end: cpu,
                                                                       wallSeconds: Double(elapsed) / 1_000_000_000))
            hostCPUBaseline = cpu
            if pacing != rate { pacing = rate }
            displaySampleStart = t
            guestCommitBaseline = sample.guestCommits
            displaySamples = 0
            displayTicks = 0
        }
    }

    private func invalidatePresentation() {
        metalRenderer?.invalidate()
        presentationEpoch &+= 1
        latestMetalRGB = nil
        pendingMetalFrame = false
        pendingMetalRedraw = false
        waitingForFirstMetalFrameSince = nil
        hasPresentedMetalFrame = false
    }

    private func failMetal() {
        guard metalRenderer != nil else { return }
        active(false)
        metalRenderer = nil
        metalError = "Metal could not display Arclet. Fully close and reopen Arclet to retry."
        ArcletBootLog.shared.write("Metal presentation unavailable")
    }

    func pulseInput() {
        let bytes = input.pulse
        if !bytes.isEmpty { engine?.writeUART(bytes) }
    }
    func clear() { input.cancel(); held = []; thumb = .zero }
    func active(_ on: Bool) {
        if on {
            guard displayLink == nil, engine != nil, metalRenderer != nil else { return }
            displaySampleStart = DispatchTime.now().uptimeNanoseconds
            displaySamples = 0
            displayTicks = 0
            guestCommitBaseline = nil
            hostCPUBaseline = appCPUSeconds()
            pacing = KodeckPacingRates()
            let target = KodeckDisplayLinkTarget(self)
            let link = CADisplayLink(target: target, selector: #selector(KodeckDisplayLinkTarget.tick(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            displayLink = link
            link.add(to: .main, forMode: .common)
            engine?.resume()
        } else {
            displayLink?.invalidate()
            displayLink = nil
            clear()
            engine?.pause()
            invalidatePresentation()
        }
    }
    var canRetrySetup: Bool { engine?.canRetrySetup == true }
    func retrySetup() { engine?.retrySetup() }

    func startEmbeddedGuest() {
        #if ARCLET_EMBEDDED_QEMU
        guard metalRenderer != nil else { return }
        connect(EmbeddedKodeckEngine.shared)
        #endif
    }
}

@main struct ArcletPadApp: App {
    var body: some Scene { WindowGroup { ConsoleView() } }
}


private final class ArcletBootLog: @unchecked Sendable {
    static let shared = ArcletBootLog()
    private let lock = NSLock()
    private let limit: UInt64 = 65_536
    private var current: URL?
    private var origin: UInt64 = 0
    private var lastWrittenElapsed: UInt64?
    private var fileLimitDropped: UInt64 = 0

    private func elapsed() -> UInt64 { (DispatchTime.now().uptimeNanoseconds - origin) / 1_000_000 }

    func begin() {
        lock.lock()
        defer { lock.unlock() }
        current = nil
        origin = DispatchTime.now().uptimeNanoseconds
        lastWrittenElapsed = nil
        fileLimitDropped = 0
        do {
            let fm = FileManager.default
            let folder = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            let url = folder.appendingPathComponent("Arclet-Boot.txt")
            let previous = folder.appendingPathComponent("Arclet-Boot-Previous.txt")
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: previous)
                try fm.moveItem(at: url, to: previous)
            }
            try Data().write(to: url, options: .atomic)
            current = url
        } catch { }
    }

    func write(_ message: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let current, let handle = try? FileHandle(forWritingTo: current) else { return }
        defer { try? handle.close() }
        do {
            let ms = elapsed()
            let line = Data("+\(ms)ms  \(message.prefix(256))\n".utf8)
            guard try handle.seekToEnd() + UInt64(line.count) <= limit else {
                if fileLimitDropped < UInt64.max { fileLimitDropped += 1 }
                return
            }
            try handle.write(contentsOf: line)
            lastWrittenElapsed = ms
            try handle.synchronize()
        } catch { /* Diagnostics cannot stop the emulator. */ }
    }

    func snapshot() throws -> URL {
        lock.lock()
        defer { lock.unlock() }
        let current = try current ?? FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask,
                 appropriateFor: nil, create: false)
            .appendingPathComponent("Arclet-Boot.txt")
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("Arclet-Boot-Share.txt")
        let previous = current.deletingLastPathComponent().appendingPathComponent("Arclet-Boot-Previous.txt")
        var data = try Data(contentsOf: current)
        if origin != 0 {
            let last = lastWrittenElapsed.map { String($0) } ?? "none"
            let info = "\n--- Export: host elapsed \(elapsed()) ms, last row elapsed \(last) ms, file-limit drops \(fileLimitDropped) ---\n"
            data.append(Data(info.utf8))
        }
        if let prior = try? Data(contentsOf: previous), !prior.isEmpty, prior.count <= Int(limit) {
            data.append(Data("\n--- Previous launch ---\n".utf8))
            data.append(prior)
        }
        try data.write(to: destination, options: .atomic)
        return destination
    }
}

private struct BootLogShare: Identifiable {
    let url: URL
    var id: URL { url }
}
private struct BootLogSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct ConsoleView: View {
    @AppStorage("showPerformanceOverlay") private var showPerformanceOverlay = false
#if targetEnvironment(simulator) && ARCLET_SIM_STORE_TEST
    @AppStorage("bootNetworkDiagnosticGuest") private var bootNetworkDiagnosticGuest = false
#endif
    @State private var requestedLaunch = false
    @State private var shareLog: BootLogShare?
    @State private var logUnavailable = false
    @State private var resetUnavailable = false
#if targetEnvironment(simulator) && ARCLET_SIM_STORE_TEST
    @State private var diagnosticRelaunch = false
#endif
    @StateObject private var panel = KodeckPanel()
    @Environment(\.scenePhase) private var phase
    private let inputTick = Timer.publish(every: 0.065, on: .main, in: .common).autoconnect()
    private let mint = Color(red: 0.65, green: 0.9, blue: 0.66)

    var body: some View {
        GeometryReader { frame in
            let layout = KodeckControlLayout(size: frame.size)
            ZStack(alignment: .topLeading) {
                screen.frame(width: layout.screen.width, height: layout.screen.height)
                    .position(x: layout.screen.midX, y: layout.screen.midY)
                artwork(layout).accessibilityHidden(true).allowsHitTesting(false)
                KodeckTouchSurface(layout: layout, enabled: phase == .active,
                                   update: panel.updateControls, activate: panel.activateButton)
                    .frame(width: frame.size.width, height: frame.size.height)
                Menu {
                    Button {
                        do { shareLog = BootLogShare(url: try ArcletBootLog.shared.snapshot()) }
                        catch { logUnavailable = true }
                    } label: { Label("Share Log", systemImage: "square.and.arrow.up") }
                    Button {
                        if !panel.reset() { resetUnavailable = true }
                    } label: { Label("Reset", systemImage: "arrow.clockwise") }
                    Toggle("Performance Overlay", isOn: $showPerformanceOverlay)
#if targetEnvironment(simulator) && ARCLET_SIM_STORE_TEST
                    if Bundle.main.url(forResource: "studio-s3-diagnostic-factory", withExtension: "bin") != nil {
                        Button {
                            bootNetworkDiagnosticGuest.toggle()
                            diagnosticRelaunch = true
                        } label: {
                            Label(bootNetworkDiagnosticGuest ? "Use Regular Guest on Next Launch" : "Use Network Diagnostic Guest on Next Launch", systemImage: "network")
                        }
                    }
#endif
                } label: {
                    HStack(spacing: 5) {
                        Text("ARCLET  /  KODECK")
                            .font(.system(.caption, design: .monospaced).weight(.bold))
                        Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .foregroundColor(mint)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Arclet Kodeck menu"))
                .position(x: frame.size.width / 2, y: 29)
            }
        }
        .background(Color(red: 0.06, green: 0.09, blue: 0.12).ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sheet(item: $shareLog) { BootLogSheet(url: $0.url) }
        .alert("Boot log unavailable", isPresented: $logUnavailable) {
            Button("OK", role: .cancel) {}
        }
        .alert("Reset unavailable", isPresented: $resetUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The virtual console hasn't started. Close and reopen Arclet to retry startup.")
        }
#if targetEnvironment(simulator) && ARCLET_SIM_STORE_TEST
        .alert("Reopen Arclet to switch guests", isPresented: $diagnosticRelaunch) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(bootNetworkDiagnosticGuest
                 ? "Fully close and reopen Arclet. The diagnostic guest starts from the bundled firmware on a separate disk. Your regular saves stay untouched."
                 : "Fully close and reopen Arclet to return to your regular guest and saves.")
        }
#endif
        .onAppear { monitorBattery(phase == .active) }
        .onChange(of: phase) { newPhase in
            monitorBattery(newPhase == .active)
            if requestedLaunch { panel.active(newPhase == .active) }
        }
        .onReceive(inputTick) { _ in
            if requestedLaunch && phase == .active { panel.pulseInput() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryLevelDidChangeNotification)
            .receive(on: RunLoop.main)) { _ in readPhoneBattery() }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)
            .receive(on: RunLoop.main)) { _ in readPhoneBattery() }
        .onDisappear {
            monitorBattery(false)
            panel.active(false)
        }
#if targetEnvironment(simulator) && ARCLET_SIM_STORE_TEST
        .task {
            guard ProcessInfo.processInfo.environment["ARCLET_SIM_STORE_TEST"] == "1" else { return }
            await runSimulatorStoreCheck()
        }
#endif
    }

#if targetEnvironment(simulator) && ARCLET_SIM_STORE_TEST
    @MainActor private func runSimulatorStoreCheck() async {
        guard !requestedLaunch,
              Bundle.main.url(forResource: "studio-s3-diagnostic-factory", withExtension: "bin") != nil else { return }
        // Only a dedicated simulator build, on a fresh CI simulator, reads this
        // flag. Use the same startup and button-pulse path as the real UI.
        UserDefaults.standard.set(true, forKey: "bootNetworkDiagnosticGuest")
        requestedLaunch = true
        panel.startEmbeddedGuest()
        panel.active(phase == .active)

        let log = ArcletBootLog.shared
        let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: false)
        let url = support?.appendingPathComponent("Arclet-Boot.txt")
        let deadline = DispatchTime.now().uptimeNanoseconds + 210_000_000_000
        var catalogReady = false
        var catalogDNSFailure = false
        while !Task.isCancelled && DispatchTime.now().uptimeNanoseconds < deadline {
            let text = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
            let readiness = SimulatorStoreCatalogGate.readiness(text)
            catalogDNSFailure = catalogDNSFailure || readiness.dnsFailure
            if readiness.ready && text.contains("First nonblank framebuffer received") {
                catalogReady = true
                break
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        guard !Task.isCancelled else { return }
        guard catalogReady else {
            log.write(catalogDNSFailure
                      ? "Simulator Store: guest DNS failed before a successful catalog HTTP 200 after SNTP sync"
                      : "Simulator Store: no catalog HTTP 200 after SNTP sync before deadline")
            return
        }
        log.write("Simulator Store: driving launcher controls")
        // Fresh profile: confirm English, move from Games to Store, open the
        // card, then confirm Install. A new pulse follows each release window.
        for button in [KodeckKey.a, .right, .a, .a] {
            guard !Task.isCancelled else { return }
            panel.activateButton(button)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }
#endif

    @MainActor private func monitorBattery(_ active: Bool) {
#if !targetEnvironment(simulator)
        let device = UIDevice.current
        device.isBatteryMonitoringEnabled = active
        if active { readPhoneBattery() }
#endif
    }

    @MainActor private func readPhoneBattery() {
#if !targetEnvironment(simulator)
        let device = UIDevice.current
        guard device.isBatteryMonitoringEnabled else { return }
        let power: KodeckPhoneBattery.Power
        switch device.batteryState {
        case .unplugged: power = .unplugged
        case .charging: power = .charging
        case .full: power = .full
        case .unknown: power = .unknown
        @unknown default: power = .unknown
        }
        let reading = KodeckPhoneBattery(level: device.batteryLevel, power: power)
        panel.setPhoneBattery(reading)
#endif
    }

    private var screen: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(Color.black)
            if let renderer = panel.metalRenderer {
                KodeckMetalScreen(renderer: renderer).allowsHitTesting(false)
            }
            if let error = panel.metalError {
                Text(error)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(8)
            } else if !requestedLaunch {
                Button {
                    requestedLaunch = true
                    panel.startEmbeddedGuest()
                    panel.active(phase == .active)
                } label: {
                    Label("Start Arclet", systemImage: "play.fill")
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .tint(mint)
            } else if !panel.hasPresentedMetalFrame {
                VStack(spacing: 4) {
                    Text(panel.status).font(.system(.caption2, design: .monospaced))
                        .multilineTextAlignment(.center).foregroundColor(.secondary).padding(5)
                    if panel.canRetrySetup {
                        Button("Retry Setup") { panel.retrySetup() }
                            .buttonStyle(.bordered)
                            .tint(mint)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityLabel("Kodeck display")
        .overlay(alignment: .topLeading) {
            if showPerformanceOverlay {
                Text(String(format: "Guest commits/s: %.1f\nNew images/s: %.1f\nDisplay callbacks/s: %.1f",
                            panel.pacing.guestCommits, panel.pacing.newImages, panel.pacing.displayTicks)
                     + "\nApp CPU: \(panel.pacing.hostCPUText) (1 core = 100%)")
                    .font(.system(.caption2, design: .monospaced))
                    .padding(5)
                    .background(Color.black.opacity(0.75))
                    .foregroundColor(mint)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
    }

    private func artwork(_ layout: KodeckControlLayout) -> some View {
        ZStack {
            ZStack {
                Circle().fill(Color.white.opacity(0.06))
                Circle().strokeBorder(mint.opacity(0.36), lineWidth: 1)
                Circle().fill(panel.thumb != .zero ? mint.opacity(0.55) : Color.white.opacity(0.18))
                    .frame(width: layout.thumbDiameter, height: layout.thumbDiameter)
                    .offset(x: panel.thumb.x * layout.stickTravel, y: panel.thumb.y * layout.stickTravel)
            }
            .frame(width: layout.stick.width, height: layout.stick.height)
            .position(x: layout.stick.midX, y: layout.stick.midY)
            ForEach(KodeckControlLayout.buttons.indices, id: \.self) { i in
                let (key, label) = KodeckControlLayout.buttons[i]
                let center = layout.center(of: key)
                let wide = key == .home || key == .shoulderL || key == .shoulderR
                let diameter = max(34, min(42, layout.diamond.width * 0.29))
                keyFace(key, label, width: wide ? (key == .home ? 78 : 56) : diameter,
                        height: wide ? 32 : diameter)
                    .position(x: center.x, y: center.y)
            }
        }
    }

    private func keyFace(_ key: KodeckKey, _ label: String, width: CGFloat, height: CGFloat) -> some View {
        Text(label).font(.system(.footnote, design: .monospaced).weight(.bold))
            .frame(width: width, height: height)
            .foregroundColor(panel.held.contains(key) ? .black : mint)
            .background(Capsule().fill(panel.held.contains(key) ? mint : Color.white.opacity(0.1)))
            .overlay(Capsule().strokeBorder(mint.opacity(0.32), lineWidth: 1))
    }
}

/// A single native touch surface provides independent touch lifetimes (including
/// cancellation), without SwiftUI drag recognizers competing across buttons.
@MainActor private struct KodeckTouchSurface: UIViewRepresentable {
    let layout: KodeckControlLayout
    let enabled: Bool
    let update: (KodeckControlState) -> Void
    let activate: (KodeckKey) -> Void

    func makeUIView(context: Context) -> KodeckTouchView { KodeckTouchView(frame: .zero) }
    func updateUIView(_ uiView: KodeckTouchView, context: Context) {
        uiView.configure(layout: layout, enabled: enabled, update: update, activate: activate)
    }
}

@MainActor private final class KodeckTouchView: UIView {
    private var layout: KodeckControlLayout?
    private var enabled = false
    private var tracker = KodeckControlTracker<ObjectIdentifier>()
    private var updateControls: ((KodeckControlState) -> Void)?
    private var activateButton: ((KodeckKey) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isMultipleTouchEnabled = true
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(layout: KodeckControlLayout, enabled: Bool,
                   update: @escaping (KodeckControlState) -> Void, activate: @escaping (KodeckKey) -> Void) {
        updateControls = update
        activateButton = activate
        guard self.layout != layout || self.enabled != enabled else { return }
        self.layout = layout
        self.enabled = enabled
        isUserInteractionEnabled = enabled
        tracker.reset()
        accessibilityElements = enabled ? KodeckControlLayout.buttons.map { key, label in
            let element = ButtonAccessibilityElement(accessibilityContainer: self)
            element.accessibilityLabel = key == .home ? "Home" : label
            element.accessibilityTraits = .button
            element.accessibilityFrameInContainerSpace = layout.rect(for: key, width: 44, height: 44)
            element.activate = { [weak self] in
                guard let self = self, self.enabled, let activate = self.activateButton else { return false }
                activate(key)
                return true
            }
            return element
        } : []
        // A geometry change can end a hold; don't publish while SwiftUI updates this view.
        DispatchQueue.main.async { [weak self] in self?.publish() }
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        enabled && layout?.hit(point) != nil
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard enabled, let layout = layout else { return }
        for touch in touches { tracker.begin(ObjectIdentifier(touch), at: touch.location(in: self), in: layout) }
        publish()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard enabled, let layout = layout else { return }
        for touch in touches { tracker.move(ObjectIdentifier(touch), to: touch.location(in: self), in: layout) }
        publish()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { release(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { release(touches) }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            tracker.reset()
            DispatchQueue.main.async { [weak self] in self?.publish() }
        }
    }

    private func release(_ touches: Set<UITouch>) {
        for touch in touches { tracker.end(ObjectIdentifier(touch)) }
        publish()
    }

    private func publish() { updateControls?(tracker.state) }
}

@MainActor private final class ButtonAccessibilityElement: UIAccessibilityElement {
    var activate: (() -> Bool)?
    override func accessibilityActivate() -> Bool { activate?() ?? false }
}

#if ARCLET_EMBEDDED_QEMU
private func receiveGuestFrame(_ bytes: UnsafePointer<UInt8>?, _ count: Int,
                               _ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    let mailbox = Unmanaged<KodeckFrameMailbox>.fromOpaque(context).takeUnretainedValue()
    if let bytes { mailbox.offer(bytes, count: count) }
    else if count == 0 { mailbox.guestDidReset() }
}

private func receiveBootTrace(_ text: UnsafePointer<CChar>?) {
    guard let text else { return }
    ArcletBootLog.shared.write("QEMU: " + String(cString: text))
}

private func receiveBootError(_ text: UnsafePointer<CChar>?) {
    guard let text else { return }
    // Keep reports local and omit app-container paths. Do not collect guest output.
    let clean = String(cString: text)
        .replacingOccurrences(of: #"(/private)?/var/(mobile/Containers|containers|folders)/[^'"\r\n]+"#,
                              with: "<app storage>", options: [.regularExpression, .caseInsensitive])
        .replacingOccurrences(of: "\n", with: " ")
    ArcletBootLog.shared.write("QEMU error: " + clean)
}

/// QEMU's Darwin coroutine backend delivers a signal to its own pthread.
/// A GCD worker is not valid for that API; use one owned, detached pthread
/// for both qemu_init and the guest main loop.
private final class GuestThreadWork: @unchecked Sendable {
    private let run: @Sendable () -> Void
    init(_ run: @escaping @Sendable () -> Void) { self.run = run }

    func start() -> Int32 {
        var attr = pthread_attr_t()
        var rc = pthread_attr_init(&attr)
        guard rc == 0 else { return rc }
        defer { pthread_attr_destroy(&attr) }
        rc = pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED)
        guard rc == 0 else { return rc }
        rc = pthread_attr_setstacksize(&attr, 2 * 1024 * 1024)
        guard rc == 0 else { return rc }
        var thread: pthread_t?
        let context = Unmanaged.passRetained(self)
        rc = pthread_create(&thread, &attr, { raw in
            let work = Unmanaged<GuestThreadWork>.fromOpaque(raw).takeRetainedValue()
            pthread_setname_np("arclet-qemu")
            autoreleasepool { work.run() }
            return nil
        }, context.toOpaque())
        if rc != 0 { context.release() }
        return rc
    }
}

/// Load only the embedded iPhoneOS framework from this app's own bundle.
/// Let the OS loader enforce normal framework signing and resolution.
private final class ArcletNative: @unchecked Sendable {
    typealias Frame = @convention(c) (UnsafePointer<UInt8>?, Int, UnsafeMutableRawPointer?) -> Void
    typealias Trace = @convention(c) (UnsafePointer<CChar>?) -> Void
    typealias Run = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?, Frame?, Trace?, Trace?, UnsafeMutableRawPointer?) -> Int32
    typealias UART = @convention(c) (UnsafePointer<UInt8>?, Int) -> Int
    typealias Battery = @convention(c) (UInt16) -> Void
    typealias Pause = @convention(c) (Int32) -> Void
    typealias Query = @convention(c) () -> Int32

    let run: Run
    let writeUART: UART
    let setBattery: Battery
    let pause: Pause
    let bootStage: Query
    let requestReset: Query
    private let handle: UnsafeMutableRawPointer

    init() throws {
        guard let url = Bundle.main.privateFrameworksURL?
            .appendingPathComponent("ArcletQemu.framework", isDirectory: true)
            .appendingPathComponent("ArcletQemu"),
            FileManager.default.isReadableFile(atPath: url.path) else {
            throw NSError(domain: "Arclet.EmbeddedFramework", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "The bundled ArcletQemu framework is missing"])
        }
        guard let opened = dlopen(url.path, RTLD_NOW | RTLD_LOCAL) else {
            throw NSError(domain: "Arclet.EmbeddedFramework", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "iOS could not load the bundled QEMU framework"])
        }
        do {
            func symbol<T>(_ name: String, as type: T.Type) throws -> T {
                guard let address = dlsym(opened, name) else {
                    throw NSError(domain: "Arclet.EmbeddedFramework", code: 3,
                                  userInfo: [NSLocalizedDescriptionKey: "Missing QEMU entry point: " + name])
                }
                return unsafeBitCast(address, to: type)
            }
            run = try symbol("arclet_qemu_run", as: Run.self)
            writeUART = try symbol("arclet_qemu_uart", as: UART.self)
            setBattery = try symbol("arclet_qemu_set_battery", as: Battery.self)
            pause = try symbol("arclet_qemu_pause", as: Pause.self)
            bootStage = try symbol("arclet_qemu_boot_stage", as: Query.self)
            requestReset = try symbol("arclet_qemu_request_reset", as: Query.self)
            // Do not unload a live runtime: QEMU owns global notifiers and worker threads.
            handle = opened
        } catch {
            dlclose(opened)
            throw error
        }
    }
}

@MainActor private final class EmbeddedKodeckEngine: KodeckEngine {
    static let shared = EmbeddedKodeckEngine()
    private let mailbox = KodeckFrameMailbox()
    private var native: ArcletNative?
    private var wantsPause = false
    private var phoneBattery = KodeckPhoneBattery.unavailable
    private enum BootPhase: String {
        case local = "Preparing local flash and eFuse"
        case findGuest = "Checking GitHub for the latest Arclet OS"
        case verifyGuestManifest = "Verifying the signed Arclet OS release"
        case downloadGuest = "Downloading Arclet OS for Studio S3"
        case verifyGuest = "Verifying the downloaded Arclet OS image"
        case saveGuest = "Saving Arclet OS for offline use"
        case checkROM = "Checking the ESP32-S3 boot ROM"
        case downloadROM = "Downloading the ESP32-S3 boot ROM"
        case verifyROM = "Verifying the ESP32-S3 boot ROM"
    }
    private var started = false
    private(set) var canRetrySetup = false
    private var startupFinished = false
    private var loggedStall = false
    private var bootPhase = BootPhase.local
    private var guestDispatchedAt: UInt64?
    private var startupWatchdog: Task<Void, Never>?
    var onStatus: ((String) -> Void)?
    var onFailure: ((String) -> Void)?

    func takeFrame() -> KodeckFrameSample {
        let frame = mailbox.take()
        if frame.changedFrame != nil && !startupFinished {
            ArcletBootLog.shared.write("First nonblank framebuffer received")
            startupFinished = true
            startupWatchdog?.cancel()
            startupWatchdog = nil
        }
        return frame
    }

    private func stage(_ phase: BootPhase) {
        guard !startupFinished, guestDispatchedAt == nil else { return }
        bootPhase = phase
        ArcletBootLog.shared.write(phase.rawValue)
        onStatus?(phase.rawValue)
    }

    private func failed(_ message: String) {
        startupFinished = true
        startupWatchdog?.cancel()
        startupWatchdog = nil
        onFailure?(message)
    }

    private func watchStartup(from start: UInt64) {
        let box = mailbox
        startupWatchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 1_000_000_000) }
                catch { return }
                guard let self, !self.startupFinished else { return }
                // Only the display link can take and present a frame.
                if box.hasVisibleFrame { return }
                let now = DispatchTime.now().uptimeNanoseconds
                if let guestStart = self.guestDispatchedAt {
                    let elapsed = (now - guestStart) / 1_000_000_000
                    let step: String
                    switch self.native?.bootStage() ?? 0 {
                    case 1: step = "Initializing QEMU"
                    case 2: step = "Waiting for QEMU's first timer callback"
                    case 3: step = "Waiting for the guest to resume"
                    case 4: step = "Waiting for the first visible frame"
                    default: step = "Loading the bundled emulator"
                    }
                    if elapsed >= 45 && !self.loggedStall {
                        self.loggedStall = true
                        ArcletBootLog.shared.write("Watchdog: \(step) stalled after \(elapsed)s")
                    }
                    self.onStatus?(elapsed >= 45
                        ? "Startup stalled: \(step) (\(elapsed)s). Reopen to retry."
                        : "\(step) (\(elapsed)s)")
                } else {
                    let elapsed = (now - start) / 1_000_000_000
                    if elapsed >= 75 && !self.loggedStall {
                        self.loggedStall = true
                        ArcletBootLog.shared.write("Watchdog: \(self.bootPhase.rawValue) stalled after \(elapsed)s")
                    }
                    self.onStatus?(elapsed >= 75
                        ? "Startup stalled: \(self.bootPhase.rawValue) (\(elapsed)s). Reopen to retry."
                        : "\(self.bootPhase.rawValue) (\(elapsed)s)")
                }
            }
        }
    }
    func writeUART(_ bytes: [UInt8]) {
        guard started else { return }
        bytes.withUnsafeBufferPointer { _ = native?.writeUART($0.baseAddress, $0.count) }
    }
    func setPhoneBattery(_ reading: KodeckPhoneBattery) {
        phoneBattery = reading
        native?.setBattery(reading.guestBits)
    }
    func pause() {
        wantsPause = true
        mailbox.setActive(false)
        native?.pause(1)
    }
    func reset() -> Bool {
        guard started, let native else { return false }
        mailbox.beginReset()
        guard native.requestReset() != 0 else { mailbox.cancelReset(); return false }
        ArcletBootLog.shared.write("Guest reset requested")
        return true
    }
    func retrySetup() {
        guard canRetrySetup, guestDispatchedAt == nil else { return }
        canRetrySetup = false
        started = false
        startupFinished = false
        loggedStall = false
        resume()
    }
    func resume() {
        wantsPause = false
        mailbox.setActive(true)
        native?.pause(0)
        guard !started else { return }
        started = true
        ArcletBootLog.shared.begin()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        ArcletBootLog.shared.write("Arclet \(version) (\(build)); iOS \(UIDevice.current.systemVersion)")
        stage(.local)
        watchStartup(from: DispatchTime.now().uptimeNanoseconds)
        let box = mailbox
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let arguments = try await Self.guestArguments { [weak self] phase in
                    DispatchQueue.main.async { self?.stage(phase) }
                }
                await MainActor.run {
                    self?.guestDispatchedAt = DispatchTime.now().uptimeNanoseconds
                    ArcletBootLog.shared.write("Starting dedicated QEMU pthread")
                    self?.onStatus?("Starting the emulator thread")
                }
                let launch = GuestThreadWork { [weak self] in
                    let signalStatus = pthread_kill(pthread_self(), 0)
                    ArcletBootLog.shared.write("QEMU pthread signal check: \(signalStatus)")
                    guard signalStatus == 0 else {
                        DispatchQueue.main.async {
                            self?.failed("The emulator thread does not support POSIX signals (\(signalStatus)).")
                        }
                        return
                    }
                    let message: String
                    do {
                        ArcletBootLog.shared.write("Loading bundled QEMU framework")
                        let native = try ArcletNative()
                        ArcletBootLog.shared.write("Bundled QEMU framework loaded")
                        DispatchQueue.main.async {
                            guard let self else { return }
                            self.native = native
                            native.setBattery(self.phoneBattery.guestBits)
                            native.pause(self.wantsPause ? 1 : 0)
                        }
                        let result = try Self.runGuest(arguments, mailbox: box, native: native)
                        ArcletBootLog.shared.write("QEMU returned status \(result)")
                        message = "Arclet stopped (\(result)). Reopen the app to start again."
                    } catch {
                        let errorCode = error as NSError
                        ArcletBootLog.shared.write("Native start failed (\(errorCode.domain) \(errorCode.code))")
                        message = "Could not start Arclet: \(error.localizedDescription). Reopen to retry."
                    }
                    DispatchQueue.main.async { self?.failed(message) }
                }
                let errorCode = launch.start()
                if errorCode != 0 {
                    ArcletBootLog.shared.write("Could not start QEMU pthread (\(errorCode))")
                    await MainActor.run {
                        self?.failed("Could not start emulator thread (\(errorCode)). Reopen to retry.")
                    }
                }
            } catch {
                let reason = error as NSError
                ArcletBootLog.shared.write("Preparing guest failed (\(reason.domain) \(reason.code))")
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.canRetrySetup = self.guestDispatchedAt == nil
                    self.failed(reason.localizedDescription)
                }
            }
        }
    }

    nonisolated private static func runGuest(_ arguments: [String], mailbox: KodeckFrameMailbox, native: ArcletNative) throws -> Int32 {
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
            native.run(argc, $0.baseAddress, receiveGuestFrame, receiveBootTrace, receiveBootError, ctx.toOpaque())
        }
    }

    nonisolated private static func preparedROM(in directory: URL, progress: @Sendable (BootPhase) -> Void) async throws -> URL {
        progress(.checkROM)
        let size = 393_216
        let digest = "b5c7090cc22efce51c1323cef31ca96fcd673a5b1d1b1017e219d393f2659913"
        let name = "esp32s3_rev0_rom"
        let source = URL(string: "https://raw.githubusercontent.com/espressif/qemu/7411393a2f61e6f0b05af00276d30780769e0839/pc-bios/esp32s3_rev0_rom.bin")!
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

        progress(.downloadROM)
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
        progress(.verifyROM)
        guard valid(bytes) else { throw CocoaError(.fileReadCorruptFile) }
        try bytes.write(to: cached, options: .atomic)
        return cached
    }

    nonisolated private static func guestArguments(progress: @Sendable (BootPhase) -> Void) async throws -> [String] {
        let fm = FileManager.default
        let flashBytes = StudioS3GuestProvisioning.flashBytes
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                 appropriateFor: nil, create: true)
#if targetEnvironment(simulator) && ARCLET_SIM_STORE_TEST
        let diagnosticURL = UserDefaults.standard.bool(forKey: "bootNetworkDiagnosticGuest")
            ? Bundle.main.url(forResource: "studio-s3-diagnostic-factory", withExtension: "bin") : nil
        let diagnosticSeed = try diagnosticURL.map { url in
            let length = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard (1...flashBytes).contains(length) else { throw CocoaError(.fileReadCorruptFile) }
            return try Data(contentsOf: url, options: .mappedIfSafe)
        }
#else
        let diagnosticSeed: Data? = nil
#endif
        let diagnosticDigest = diagnosticSeed.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
        let base = StudioS3GuestStorage.directory(in: support, diagnosticFactoryDigest: diagnosticDigest)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        let flash = base.appendingPathComponent("flash.bin")
        let efuse = base.appendingPathComponent("efuse.bin")

        if var fixture = diagnosticSeed, let digest = diagnosticDigest {
            ArcletBootLog.shared.write("Guest storage: network diagnostic factory sha256 " + digest)
            if !fm.fileExists(atPath: flash.path) {
                fixture.append(Data(repeating: 0xff, count: flashBytes - fixture.count))
                try fixture.write(to: flash, options: .atomic)
            }
        } else {
            ArcletBootLog.shared.write("Guest storage: regular")
            let version = try await StudioS3GuestProvisioning.provisionFlash(at: flash) { stage in
                switch stage {
                case .findRelease: progress(.findGuest)
                case .verifyManifest: progress(.verifyGuestManifest)
                case .downloadFactory: progress(.downloadGuest)
                case .verifyFactory: progress(.verifyGuest)
                case .saveFactory: progress(.saveGuest)
                }
            }
            if let version { ArcletBootLog.shared.write("Installed signed Studio S3 factory v" + version) }
        }
        try StudioS3GuestProvisioning.checkExistingFlash(at: flash)
        if !fm.fileExists(atPath: efuse.path) {
            var bytes = Data(repeating: 0, count: 1024)
            bytes[64] = 1 // Studio S3 ADC calibration fixture, not a physical device identity.
            try bytes.write(to: efuse, options: .atomic)
        }
        let rom = try await preparedROM(in: base, progress: progress)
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
                // At reset the virtual hardware starts unknown until the host publishes its latest sample.
                "-device", "loader,addr=0x20030000,data=0x414300ff,data-len=4", "-no-reboot"]
    }
}
#endif
