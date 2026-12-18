import AppKit
import Carbon.HIToolbox
import MirrorCore

/// Only the focused mirror routes events here. Mac clipboard, window and menu
/// shortcuts are deliberately left to MirrorPlaybackWindow and AppKit.
enum AndroidKeyboard: Equatable {
    case toggleTyping, endTyping, toggleAudio, toggleDisplay, startGame, unsupported
    case send(AndroidControl)

    static func action(code: UInt16, flags: NSEvent.ModifierFlags, characters: String?, typing: Bool) -> Self? {
        let key = Int(code)
        let mods = flags.intersection([.command, .option, .shift, .control])
        if mods == .option {
            switch key {
            case kVK_ANSI_G: return .startGame
            case kVK_ANSI_K: return .toggleTyping
            case kVK_ANSI_M: return .toggleAudio
            case kVK_ANSI_D: return .toggleDisplay
            case kVK_ANSI_L: return .send(.key(.power))
            case kVK_ANSI_U: return .send(.key(.wake))
            case kVK_ANSI_N: return .send(.notifications)
            case kVK_ANSI_Q: return .send(.quickSettings)
            case kVK_ANSI_S: return .send(.key(.overview))
            case kVK_ANSI_R: return .send(.rotate)
            case kVK_LeftArrow: return .send(.key(.back))
            case kVK_UpArrow: return .send(.key(.volumeUp))
            case kVK_DownArrow: return .send(.key(.volumeDown))
            default: return nil
            }
        }
        if key == kVK_ANSI_Z {
            if mods == .command { return .send(.undo) }
            if mods == [.command, .shift] { return .send(.redo) }
        }
        guard typing, mods.isEmpty || mods == .shift else { return nil }
        let button: AndroidMirrorKey
        switch key {
        case kVK_Escape: return .endTyping
        case kVK_Return, kVK_ANSI_KeypadEnter: button = .enter
        case kVK_Delete: button = .backspace
        case kVK_ForwardDelete: button = .forwardDelete
        case kVK_Tab: button = .tab
        case kVK_Space: button = .space
        case kVK_Home: button = .lineStart
        case kVK_End: button = .lineEnd
        case kVK_PageUp: button = .pageUp
        case kVK_PageDown: button = .pageDown
        case kVK_LeftArrow: button = .left
        case kVK_RightArrow: button = .right
        case kVK_UpArrow: button = .up
        case kVK_DownArrow: button = .down
        default:
            guard let characters, !characters.isEmpty else { return nil }
            if characters.unicodeScalars.first.map({ (0xf700...0xf8ff).contains($0.value) }) == true { return nil }
            guard characters.utf8.count == 1, let byte = characters.utf8.first,
                  (32...126).contains(byte) else { return .unsupported }
            return .send(.character(characters))
        }
        return .send(.key(button, shift: mods == .shift))
    }

    var canRepeat: Bool {
        switch self {
        case .send(.character), .send(.key(.volumeUp, _)), .send(.key(.volumeDown, _)),
             .send(.key(.backspace, _)), .send(.key(.forwardDelete, _)), .send(.key(.space, _)),
             .send(.key(.left, _)), .send(.key(.right, _)), .send(.key(.up, _)), .send(.key(.down, _)): return true
        default: return false
        }
    }
}
