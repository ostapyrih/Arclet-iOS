import Combine
import SwiftUI
import CoreGraphics

/// The engine supplies guest UART bytes and RGB565 frames in its own process.
/// The iOS app must embed the interpreter before this view can boot a guest.
@MainActor protocol KodeckEngine: AnyObject {
    var onFrame: ((Data) -> Void)? { get set }
    var onFailure: ((String) -> Void)? { get set }
    func writeUART(_ bytes: [UInt8])
    func pause()
    func resume()
}

@MainActor final class KodeckPanel: ObservableObject {
    @Published private(set) var image: CGImage?
    @Published private(set) var held: Set<KodeckKey> = []
    @Published private(set) var status = "Emulator core not linked"
    private var input = KodeckInput()
    private var engine: KodeckEngine?

    func connect(_ engine: KodeckEngine) {
        clear()
        self.engine?.pause()
        self.engine = engine
        status = "Waiting for Arclet OS"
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
        let bytes = input.pulse
        if !bytes.isEmpty { engine?.writeUART(bytes) }
    }
    func clear() { input.cancel(); held = [] }
    func active(_ on: Bool) {
        if on { engine?.resume() }
        else { clear(); engine?.pause() }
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
