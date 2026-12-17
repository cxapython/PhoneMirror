import AppKit

/// ANSI Mac virtual key codes -> USB keyboard usages. The phone, not the Mac,
/// applies its selected hardware keyboard layout and input method.
struct IOSKeyboard {
    private static let usages: [UInt16: UInt8] = [
        0: 4, 11: 5, 8: 6, 2: 7, 14: 8, 3: 9, 5: 10, 4: 11, 34: 12, 38: 13,
        40: 14, 37: 15, 46: 16, 45: 17, 31: 18, 35: 19, 12: 20, 15: 21,
        1: 22, 17: 23, 32: 24, 9: 25, 13: 26, 7: 27, 16: 28, 6: 29,
        18: 30, 19: 31, 20: 32, 21: 33, 23: 34, 22: 35, 26: 36, 28: 37, 25: 38, 29: 39,
        36: 40, 51: 42, 48: 43, 49: 44, 27: 45, 24: 46, 33: 47, 30: 48, 42: 49,
        41: 51, 39: 52, 50: 53, 43: 54, 47: 55, 44: 56, 115: 74, 116: 75, 117: 76,
        119: 77, 121: 78, 124: 79, 123: 80, 125: 81, 126: 82,
        75: 84, 67: 85, 78: 86, 69: 87, 76: 88, 83: 89, 84: 90, 85: 91,
        86: 92, 87: 93, 88: 94, 89: 95, 91: 96, 92: 97, 82: 98, 65: 99
    ]
    private var held: Set<UInt8> = []
    private var previous: [UInt8] = []

    mutating func report(code: UInt16, type: NSEvent.EventType, flags: NSEvent.ModifierFlags) -> [UInt8]? {
        if type != .flagsChanged {
            guard let usage = Self.usages[code] else { return nil }
            if type == .keyDown {
                guard held.count < 6 else { return nil }
                held.insert(usage)
            } else if type == .keyUp { held.remove(usage) }
        }
        var next = held.sorted()
        if !next.isEmpty {
            if flags.contains(.shift) { next.append(0xe1) }
            if flags.contains(.control) { next.append(0xe0) }
        }
        guard next != previous else { return nil }
        previous = next
        return next
    }
}
