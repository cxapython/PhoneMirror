import AppKit
import MirrorCore

/// Capture and playback use the same physical key positions, even under a Chinese input source.
enum GameKeyEvent {
    typealias Key = HIDGameInput.Key
    private static let keys: [UInt16: Key] = [
        0: .a, 1: .s, 2: .d, 3: .f, 4: .h, 5: .g, 6: .z, 7: .x, 8: .c, 9: .v,
        11: .b, 12: .q, 13: .w, 14: .e, 15: .r, 16: .y, 17: .t, 18: .one, 19: .two,
        20: .three, 21: .four, 22: .six, 23: .five, 24: .equal, 25: .nine, 26: .seven,
        27: .minus, 28: .eight, 29: .zero, 30: .rightBracket, 31: .o, 32: .u, 33: .leftBracket,
        34: .i, 35: .p, 36: .enter, 37: .l, 38: .j, 39: .quote, 40: .k, 41: .semicolon,
        42: .backslash, 43: .comma, 44: .slash, 45: .n, 46: .m, 47: .period, 48: .tab,
        49: .space, 50: .grave, 51: .backspace, 123: .left, 124: .right, 125: .down, 126: .up,
        122: .f1, 120: .f2, 99: .f3, 118: .f4, 96: .f5, 97: .f6, 98: .f7, 100: .f8,
        101: .f9, 109: .f10, 103: .f11, 111: .f12
    ]

    static func input(_ event: NSEvent) -> (Key, Bool)? {
        switch event.type {
        case .keyDown, .keyUp:
            return keys[event.keyCode].map { ($0, event.type == .keyDown) }
        case .flagsChanged:
            switch event.keyCode {
            case 56, 60: return (.shift, event.modifierFlags.contains(.shift))
            case 58, 61: return (.option, event.modifierFlags.contains(.option))
            case 59, 62: return (.control, event.modifierFlags.contains(.control))
            default: return nil
            }
        case .leftMouseDown, .leftMouseUp: return (.leftMouse, event.type == .leftMouseDown)
        case .rightMouseDown, .rightMouseUp: return (.rightMouse, event.type == .rightMouseDown)
        case .otherMouseDown, .otherMouseUp:
            let down = event.type == .otherMouseDown
            switch event.buttonNumber {
            case 2: return (.middleMouse, down)
            case 3: return (.mouse4, down)
            case 4: return (.mouse5, down)
            default: return nil
            }
        default: return nil
        }
    }
}
