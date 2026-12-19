import Foundation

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
