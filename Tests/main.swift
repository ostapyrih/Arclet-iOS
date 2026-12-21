import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

precondition(KodeckKey.home.rawValue == 0x71)
precondition(KodeckKey.a.rawValue == 0x41)
precondition(KodeckKey.b.rawValue == 0x42)
precondition(KodeckKey.x.rawValue == 0x86 && KodeckKey.y.rawValue == 0x87)
precondition(KodeckKey.shoulderL.rawValue == 0x88 && KodeckKey.shoulderR.rawValue == 0x89)
precondition(KodeckKey.stick(x: 0.1, y: 0.1).isEmpty)
precondition(KodeckKey.stick(x: 0.8, y: -0.8) == [.stickRight, .stickUp])
var input = KodeckInput()
input.set(.a, down: true)
input.move(x: -1, y: 1)
precondition(input.pulse == [0x41, 0x90, 0x93])
input.set(.a, down: false)
input.move(x: 0, y: 0)
precondition(input.pulse.isEmpty)
input.set(.y, down: true)
input.cancel()
precondition(input.pulse.isEmpty)
precondition(KodeckVideo.rgba(Data(repeating: 0, count: KodeckVideo.byteCount - 1)) == nil)
var pixels = Data(repeating: 0, count: KodeckVideo.byteCount)
pixels.replaceSubrange(0..<6, with: [0x00, 0xf8, 0xe0, 0x07, 0x1f, 0x00])
let rgba = KodeckVideo.rgba(pixels)!
precondition(Array(rgba.prefix(16)) == [255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 0, 0, 0, 255])
let frameMailbox = KodeckFrameMailbox()
var liveRGB = [UInt8](repeating: 0, count: KodeckVideo.byteCount)
func guestCommit(_ count: Int = KodeckVideo.byteCount) {
    liveRGB.withUnsafeBufferPointer { frameMailbox.offer($0.baseAddress!, count: count) }
}
guestCommit(KodeckVideo.byteCount - 1)
precondition(frameMailbox.take().guestCommits == 0)
guestCommit()
let blankCommit = frameMailbox.take()
precondition(blankCommit.changedFrame == nil && blankCommit.guestCommits == 1)
precondition(!frameMailbox.hasVisibleFrame)
liveRGB[0] = 9
liveRGB[liveRGB.count - 1] = 10
guestCommit()
liveRGB[0] = 20  // The next guest frame is only partially drawn.
let stableCommit = frameMailbox.take()
precondition(stableCommit.changedFrame?.first == 9 && stableCommit.changedFrame?.last == 10)
precondition(stableCommit.guestCommits == 2 && frameMailbox.hasVisibleFrame)
precondition(frameMailbox.take().changedFrame == nil)
liveRGB[liveRGB.count - 1] = 21
guestCommit()
liveRGB[0] = 30
liveRGB[liveRGB.count - 1] = 31
guestCommit()
let latestCommit = frameMailbox.take()
precondition(latestCommit.changedFrame?.first == 30 && latestCommit.changedFrame?.last == 31)
precondition(latestCommit.guestCommits == 4)  // Batched host tick did not erase a guest commit.
guestCommit()
let repeatedCommit = frameMailbox.take()
precondition(repeatedCommit.changedFrame == nil && repeatedCommit.guestCommits == 5)
liveRGB = [UInt8](repeating: 0, count: KodeckVideo.byteCount)
guestCommit()
precondition(frameMailbox.take().changedFrame?.allSatisfy { $0 == 0 } == true)
precondition(KodeckHostCPU.percent(start: 2, end: 5, wallSeconds: 2) == 150)
precondition(KodeckHostCPU.percent(start: nil, end: 5, wallSeconds: 2) == nil)
precondition(KodeckHostCPU.percent(start: 5, end: 2, wallSeconds: 2) == nil)
precondition(KodeckHostCPU.percent(start: 2, end: 5, wallSeconds: 0) == nil)
print("Kodeck exact completed-frame snapshots, repeats, RGB565, and host CPU accounting passed")

precondition(KodeckPhoneBattery(level: 0.569, power: .charging).label == "iPhone 57% · Charging")
precondition(KodeckPhoneBattery(level: 1, power: .full).label == "iPhone 100% · Full")
precondition(KodeckPhoneBattery(level: 1, power: .unplugged).label == "iPhone 100% · Unplugged")
precondition(KodeckPhoneBattery(level: 0, power: .unplugged).label == "iPhone 0% · Unplugged")
precondition(KodeckPhoneBattery(level: 0.3, power: .unknown).label == "iPhone 30% · Power unknown")
precondition(KodeckPhoneBattery(level: -1, power: .charging).label == "iPhone · Charging")
for invalid: Float in [-1, 1.01, .nan, .infinity] {
    precondition(KodeckPhoneBattery(level: invalid, power: .unknown) == .unavailable)
}
precondition(KodeckPhoneBattery.unavailable.label == "iPhone battery unavailable")
print("iPhone battery status, unplugged/full distinction and unknown values passed")

func shifted(_ center: CGPoint, x: CGFloat = 0, y: CGFloat = 0) -> CGPoint {
    CGPoint(x: center.x + x, y: center.y + y)
}

func verifyTouchLayout(_ size: CGSize) {
    let layout = KodeckControlLayout(size: size)
    let stickCenter = CGPoint(x: layout.stick.midX, y: layout.stick.midY)
    let screenCenter = CGPoint(x: layout.screen.midX, y: layout.screen.midY)
    precondition(layout.hit(screenCenter) == nil)
    precondition(layout.hit(stickCenter) == .stick)
    precondition(layout.screen.width > 290 && layout.screen.height * 4 == layout.screen.width * 3)
    precondition(layout.screen.minX >= layout.stick.maxX && layout.screen.maxX <= layout.diamond.minX)

    // Every button contains an unobstructed 44pt touch target in landscape.
    for (key, _) in KodeckControlLayout.buttons {
        let center = layout.center(of: key)
        for dx in -22...22 {
            for dy in -22...22 where dx * dx + dy * dy <= 22 * 22 {
                precondition(layout.hit(shifted(center, x: CGFloat(dx), y: CGFloat(dy))) == .key(key))
            }
        }
    }

    var touches = KodeckControlTracker<Int>()
    let a = layout.center(of: .a)
    let b = layout.center(of: .b)
    let l = layout.center(of: .shoulderL)
    touches.begin(1, at: a, in: layout)
    touches.begin(2, at: stickCenter, in: layout)
    touches.begin(3, at: l, in: layout)
    touches.begin(4, at: a, in: layout)
    precondition(touches.state.keys == [.a, .shoulderL])
    touches.move(2, to: shifted(stickCenter, x: layout.stickTravel * 0.1), in: layout)
    let first = touches.state.thumb
    precondition(first.x > 0 && touches.state.keys == [.a, .shoulderL])
    touches.move(2, to: shifted(stickCenter, x: layout.stickTravel * 0.2), in: layout)
    precondition(touches.state.thumb.x > first.x && touches.state.keys == [.a, .shoulderL])

    touches.move(2, to: shifted(stickCenter, x: 200, y: -200), in: layout)
    let rim = touches.state.thumb
    precondition(abs(hypot(rim.x, rim.y) - 1) < 0.000001)
    precondition(touches.state.keys == [.a, .shoulderL, .stickRight, .stickUp])
    touches.begin(5, at: stickCenter, in: layout) // a second touch must not steal the stick
    touches.move(5, to: shifted(stickCenter, x: -200), in: layout)
    touches.end(5)
    precondition(touches.state.thumb == rim)

    touches.move(1, to: b, in: layout) // drift must neither release A nor press B
    precondition(touches.state.buttons == [.a, .shoulderL])
    touches.end(1)
    precondition(touches.state.buttons == [.a, .shoulderL]) // finger 4 still holds A
    touches.begin(6, at: b, in: layout)
    precondition(touches.state.buttons == [.a, .b, .shoulderL])
    touches.end(4)
    touches.end(2)
    precondition(touches.state.thumb == .zero && touches.state.keys == [.b, .shoulderL])

    touches.begin(7, at: screenCenter, in: layout)
    touches.move(7, to: a, in: layout)
    precondition(touches.state.buttons == [.b, .shoulderL]) // the display does not capture controls
    touches.reset()
    precondition(touches.state == KodeckControlState())
}

verifyTouchLayout(CGSize(width: 667, height: 375)) // iPhone 6s landscape
verifyTouchLayout(CGSize(width: 756, height: 369)) // iPhone 13 landscape, conservative safe area
print("Kodeck landscape hit targets, multitouch, cancellation and full-radius thumb passed")

let support = URL(fileURLWithPath: "/arclet-test-support", isDirectory: true)
let regular = StudioS3GuestStorage.directory(in: support, diagnosticFactoryDigest: nil)
let legacyDiagnostic = support.appendingPathComponent("StudioS3Diagnostic", isDirectory: true)
let firstDigest = String(repeating: "a", count: 64)
let secondDigest = String(repeating: "b", count: 64)
let first = StudioS3GuestStorage.directory(in: support, diagnosticFactoryDigest: firstDigest)
let second = StudioS3GuestStorage.directory(in: support, diagnosticFactoryDigest: secondDigest)
precondition(regular == support.appendingPathComponent("StudioS3", isDirectory: true))
precondition(first != legacyDiagnostic && first != regular && first != second)
precondition(first.deletingLastPathComponent() == legacyDiagnostic)
precondition(first.lastPathComponent == firstDigest)
precondition(first == StudioS3GuestStorage.directory(in: support, diagnosticFactoryDigest: firstDigest))
print("Studio S3 diagnostic factory generations are isolated from regular and existing disks")

func netdiag(_ service: String, _ stage: String, _ status: Int) -> String {
    "+100ms  QEMU: [netdiag] service=\(service) stage=\(stage) elapsed_ms=1 status=\(status)\n"
}
let timeOK = netdiag("time", "sntp_ready", 0)
let beginCatalog = netdiag("worker", "store_start", 0)
let endCatalog = netdiag("worker", "store_end", 0)
let httpOK = netdiag("http", "body_end", 200)
let dnsError = netdiag("http", "dns_failed", 32769)
let failedCatalog = SimulatorStoreCatalogGate.readiness(httpOK + timeOK + beginCatalog + dnsError + endCatalog)
precondition(!failedCatalog.ready && failedCatalog.dnsFailure)
precondition(!SimulatorStoreCatalogGate.readiness(timeOK + httpOK + beginCatalog + endCatalog).ready)
precondition(!SimulatorStoreCatalogGate.readiness(timeOK + beginCatalog + httpOK).ready)
precondition(SimulatorStoreCatalogGate.readiness(timeOK + beginCatalog + dnsError + endCatalog + beginCatalog + httpOK + endCatalog).ready)
print("Simulator Store input gate rejects returned-but-DNS-failed catalog")
