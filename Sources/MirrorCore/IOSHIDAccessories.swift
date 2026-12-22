import Foundation

public enum IOSLandscapeMode: Hashable {
    case automatic, left, right

    public func resolve(frame: CGSize, detected: IOSHIDOrientation?) -> IOSHIDOrientation {
        guard frame.width > frame.height else { return .portrait }
        switch self {
        case .automatic: return detected == .portLeft ? .portLeft : .portRight
        case .left: return .portLeft
        case .right: return .portRight
        }
    }
}

public enum IOSHIDEvent: Equatable, Sendable {
    case orientation(IOSHIDOrientation?)
    case clipboardReady, clipboardError, keyboardError
    case dimmed(Bool), brightnessError, buttonError, volumeError

    init?(_ line: String) {
        switch line {
        case "ORIENTATION LEFT": self = .orientation(.portLeft)
        case "ORIENTATION RIGHT": self = .orientation(.portRight)
        case "ORIENTATION PORTRAIT": self = .orientation(.portrait)
        case "ORIENTATION UNKNOWN": self = .orientation(nil)
        case "CLIP_READY": self = .clipboardReady
        case "CLIP_ERROR": self = .clipboardError
        case "BUTTON_ERROR": self = .buttonError
        case "VOLUME_ERROR": self = .volumeError
        case "KEYBOARD_ERROR": self = .keyboardError
        case "DIMMED": self = .dimmed(true)
        case "BRIGHTENED": self = .dimmed(false)
        case "BRIGHTNESS_ERROR": self = .brightnessError
        default: return nil
        }
    }
}

/// stderr is independent of the single READY response. Ignore unrecognized
/// diagnostics and discard oversized lines, including fragmented ones.
struct IOSHIDEventReader {
    private var line = Data()
    mutating func read(_ chunk: Data) -> [IOSHIDEvent] {
        var result: [IOSHIDEvent] = []
        for byte in chunk {
            if byte == 10 {
                if let event = IOSHIDEvent(String(decoding: line, as: UTF8.self)) { result.append(event) }
                line.removeAll(keepingCapacity: true)
            } else if line.count < 64 { line.append(byte) }
        }
        return result
    }
}

extension IOSHIDControl {
    // Extension records share the gesture header size. Keyboard reports carry
    // the complete pressed set, including modifiers, zero-padded to eight slots.
    public func sendKeys(_ usages: [UInt8]) -> Bool {
        guard usages.count <= 8, usages.allSatisfy({ (1...0xe7).contains($0) }) else { return false }
        return send(Data([0x30] + usages) + Data(count: 8 - usages.count))
    }

    public func endKeyboard() { _ = send(Data([0x33]) + Data(count: 8)) }

    public static let clipboardLimit = 8192
    public func writeClipboard(_ text: String) -> Bool {
        let n = text.utf8.count
        guard (1...Self.clipboardLimit).contains(n) else { return false }
        var packet = Data([0x31, UInt8(truncatingIfNeeded: n), UInt8(n >> 8)]) + Data(count: 6)
        packet.append(contentsOf: text.utf8)
        return send(packet)
    }

    public func pasteClipboard() -> Bool { send(Data([0x34]) + Data(count: 8)) }

    public func setMacOnly(_ enabled: Bool) -> Bool {
        send(Data([0x39, enabled ? 1 : 0]) + Data(count: 7))
    }

    public func setDimmed(_ dim: Bool) -> Bool {
        send(Data([0x32, dim ? 1 : 0]) + Data(count: 7))
    }
}

public enum IOSDeviceButton: UInt8, Sendable { case power = 1, softwareKeyboard, home, pauseMedia, volumeUp, volumeDown }

extension IOSHIDControl {
    public func press(_ button: IOSDeviceButton) -> Bool {
        send(Data([0x37, button.rawValue]) + Data(count: 7))
    }
}

extension MirrorGesture {
    public static func systemPanel(controlCenter: Bool) -> Self {
        let x: CGFloat = controlCenter ? 0.92 : 0.32
        return Self(steps: [Step(points: [CGPoint(x: x, y: 0)], milliseconds: 0),
                            Step(points: [CGPoint(x: x, y: 0.56)], milliseconds: 290)])
    }
}
