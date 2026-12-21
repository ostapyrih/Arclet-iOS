import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Studio's full-system UART mapping for Arclet OS studio-kodeck-v05.
enum KodeckKey: UInt8, CaseIterable {
    case up = 0x55, down = 0x44, left = 0x4c, right = 0x52
    case a = 0x41, b = 0x42, home = 0x71
    case x = 0x86, y = 0x87, shoulderL = 0x88, shoulderR = 0x89
    case stickLeft = 0x90, stickRight = 0x91, stickUp = 0x92, stickDown = 0x93

    static func stick(x: Double, y: Double, deadZone: Double = 0.30) -> Set<Self> {
        var buttons: Set<Self> = []
        if x < -deadZone { buttons.insert(.stickLeft) }
        if x > deadZone { buttons.insert(.stickRight) }
        if y < -deadZone { buttons.insert(.stickUp) }
        if y > deadZone { buttons.insert(.stickDown) }
        return buttons
    }
}

/// Each UART pulse lasts 150 guest ms. Use a short host interval while held.
struct KodeckInput {
    private(set) var keys: Set<KodeckKey> = []
    mutating func set(_ key: KodeckKey, down: Bool) {
        if down { keys.insert(key) } else { keys.remove(key) }
    }
    mutating func move(x: Double, y: Double) {
        keys.subtract([.stickLeft, .stickRight, .stickUp, .stickDown])
        keys.formUnion(KodeckKey.stick(x: x, y: y))
    }
    mutating func cancel() { keys.removeAll() }
    var pulse: [UInt8] { keys.map { $0.rawValue }.sorted() }
}

enum KodeckControl: Equatable {
    case key(KodeckKey)
    case stick
}

/// The same geometry places the drawn pad and routes touches in safe-area points.
struct KodeckControlLayout: Equatable {
    let size: CGSize
    let stick: CGRect
    let diamond: CGRect
    let screen: CGRect
    let thumbDiameter: CGFloat = 38

    static let buttons: [(KodeckKey, String)] = [
        (.shoulderL, "L"), (.shoulderR, "R"), (.y, "Y"), (.x, "X"),
        (.b, "B"), (.a, "A"), (.home, "HOME")
    ]

    init(size: CGSize) {
        self.size = size
        let side = max(1, min(148, size.width * 0.215, size.height - 116))
        let y = (size.height - side) / 2
        stick = CGRect(x: 12, y: y, width: side, height: side)
        diamond = CGRect(x: size.width - 12 - side, y: y, width: side, height: side)
        let displayWidth = max(0, min(diamond.minX - stick.maxX - 20, (size.height - 116) * 4 / 3))
        screen = CGRect(x: (size.width - displayWidth) / 2, y: (size.height - displayWidth * 3 / 4) / 2,
                        width: displayWidth, height: displayWidth * 3 / 4)
    }

    var stickTravel: CGFloat { max(1, (stick.width - thumbDiameter) / 2) }

    func center(of key: KodeckKey) -> CGPoint {
        let middle = CGPoint(x: diamond.midX, y: diamond.midY)
        let spacing = diamond.width * 0.29
        switch key {
        case .shoulderL: return CGPoint(x: 48, y: 29)
        case .shoulderR: return CGPoint(x: size.width - 48, y: 29)
        case .home: return CGPoint(x: size.width / 2, y: size.height - 29)
        case .x: return CGPoint(x: middle.x - spacing, y: middle.y)
        case .b: return CGPoint(x: middle.x + spacing, y: middle.y)
        case .y: return CGPoint(x: middle.x, y: middle.y - spacing)
        case .a: return CGPoint(x: middle.x, y: middle.y + spacing)
        default: preconditionFailure("Not a panel button: \(key)")
        }
    }

    func rect(for key: KodeckKey, width: CGFloat, height: CGFloat) -> CGRect {
        let point = center(of: key)
        return CGRect(x: point.x - width / 2, y: point.y - height / 2, width: width, height: height)
    }

    func hit(_ point: CGPoint) -> KodeckControl? {
        for key in [KodeckKey.shoulderL, .shoulderR, .home] {
            if rect(for: key, width: key == .home ? 100 : 72, height: 48).contains(point) { return .key(key) }
        }
        if diamond.contains(point) {
            // Closest cardinal button by angle; wedges partition the entire pad with no overlapping hits.
            let x = point.x - diamond.midX, y = point.y - diamond.midY
            if abs(x) > abs(y) { return .key(x < 0 ? .x : .b) }
            return .key(y < 0 ? .y : .a)
        }
        guard stick.contains(point),
              hypot(point.x - stick.midX, point.y - stick.midY) <= stick.width / 2 else { return nil }
        return .stick
    }

    func stickVector(at point: CGPoint) -> CGPoint {
        let x = (point.x - stick.midX) / stickTravel, y = (point.y - stick.midY) / stickTravel
        let scale = max(1, hypot(x, y))
        return CGPoint(x: x / scale, y: y / scale)
    }
}

struct KodeckControlState: Equatable {
    var buttons: Set<KodeckKey> = []
    var thumb: CGPoint = .zero

    var keys: Set<KodeckKey> {
        buttons.union(KodeckKey.stick(x: Double(thumb.x), y: Double(thumb.y)))
    }
}

/// A touch owns its starting button until lift/cancel, even if it drifts.
struct KodeckControlTracker<TouchID: Hashable> {
    private var owners: [TouchID: KodeckControl] = [:]
    private var thumb: CGPoint = .zero

    var state: KodeckControlState {
        KodeckControlState(buttons: Set(owners.values.compactMap {
            if case let .key(key) = $0 { return key }
            return nil
        }), thumb: thumb)
    }

    mutating func begin(_ id: TouchID, at point: CGPoint, in layout: KodeckControlLayout) {
        guard owners[id] == nil, let control = layout.hit(point) else { return }
        if control == .stick {
            guard !owners.values.contains(.stick) else { return }
            thumb = layout.stickVector(at: point)
        }
        owners[id] = control
    }

    mutating func move(_ id: TouchID, to point: CGPoint, in layout: KodeckControlLayout) {
        if owners[id] == .stick { thumb = layout.stickVector(at: point) }
    }

    mutating func end(_ id: TouchID) {
        if owners.removeValue(forKey: id) == .stick { thumb = .zero }
    }

    mutating func reset() { owners.removeAll(); thumb = .zero }
}

enum StudioS3GuestStorage {
    static func directory(in support: URL, diagnosticFactoryDigest: String?) -> URL {
        guard let diagnosticFactoryDigest else {
            return support.appendingPathComponent("StudioS3", isDirectory: true)
        }
        return support.appendingPathComponent("StudioS3Diagnostic", isDirectory: true)
            .appendingPathComponent(diagnosticFactoryDigest, isDirectory: true)
    }
}

#if !os(iOS) || targetEnvironment(simulator)
/// The worker's end marker reports completion, not a successfully fetched catalog.
enum SimulatorStoreCatalogGate {
    static func readiness(_ log: String) -> (ready: Bool, dnsFailure: Bool) {
        var synced = false, inCatalog = false, receivedBody = false, dnsFailure = false
        for line in log.split(separator: "\n") {
            guard let marker = line.range(of: "ms  QEMU: [netdiag] service="),
                  line.first == "+", line[line.index(after: line.startIndex)..<marker.lowerBound].allSatisfy(\.isNumber)
            else { continue }
            let fields = line[marker.upperBound...].split(separator: " ")
            guard fields.count == 4, fields[1].hasPrefix("stage="),
                  fields[2].hasPrefix("elapsed_ms="), fields[3].hasPrefix("status="),
                  UInt(fields[2].dropFirst(11)) != nil,
                  let status = Int(fields[3].dropFirst(7)) else { continue }
            let service = fields[0], stage = fields[1].dropFirst(6)
            if service == "time", stage == "sntp_ready", status == 0 { synced = true }
            guard synced else { continue }
            if service == "worker", stage == "store_start", status == 0 {
                inCatalog = true
                receivedBody = false
            } else if inCatalog {
                if service == "http", stage == "body_end", status == 200 { receivedBody = true }
                if service == "http", stage == "dns_failed" { dnsFailure = true }
                if service == "worker", stage == "store_end" {
                    if receivedBody, status == 0 { return (true, dnsFailure) }
                    inCatalog = false
                }
            }
        }
        return (false, dnsFailure)
    }
}
#endif

/// The phone battery shown in the host status, not the virtual console battery.
struct KodeckPhoneBattery: Equatable {
    enum Power: String {
        case unknown = "Power unknown"
        case unplugged = "Unplugged"
        case charging = "Charging"
        case full = "Full"
    }

    let percent: Int?
    let power: Power

    init(level: Float, power: Power) {
        percent = level.isFinite && (0...1).contains(level)
            ? Int((level * 100).rounded()) : nil
        self.power = power
    }

    static let unavailable = Self(level: -1, power: .unknown)

    var label: String {
        if let percent { return "iPhone \(percent)% · \(power.rawValue)" }
        if power != .unknown { return "iPhone · \(power.rawValue)" }
        return "iPhone battery unavailable"
    }
}
