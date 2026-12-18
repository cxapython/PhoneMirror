import Foundation

/// Pure input state. Each update is a full five-slot snapshot, including explicit
/// vacancies. The helper compares adjacent snapshots to lift only missing IDs.
public struct HIDGameInput {
    public typealias Frame = [CGPoint?]
    public enum Key: String, Codable, Sendable {
        case a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r, s, t, u, v, w, x, y, z
        case zero = "0", one = "1", two = "2", three = "3", four = "4", five = "5"
        case six = "6", seven = "7", eight = "8", nine = "9"
        case leftMouse, rightMouse, middleMouse, mouse4, mouse5
        case shift, control, option, space, tab, enter, backspace, up, down, left, right
        case minus = "-", equal = "=", comma = ",", period = ".", slash = "/", backslash = "\\"
        case semicolon = ";", quote = "'", grave = "`", leftBracket = "[", rightBracket = "]"
        case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10, f11, f12

        public var label: String {
            switch self {
            case .leftMouse: return "左键"
            case .rightMouse: return "右键"
            case .middleMouse: return "中键"
            case .mouse4: return "侧键4"
            case .mouse5: return "侧键5"
            case .space: return "空格"
            case .shift: return "⇧"
            case .control: return "⌃"
            case .option: return "⌥"
            case .enter: return "回车"
            case .backspace: return "退格"
            case .up: return "↑"
            case .down: return "↓"
            case .left: return "←"
            case .right: return "→"
            default: return rawValue.uppercased()
            }
        }
    }

    private enum Finger: Equatable { case button(String), stick, look, zoomLeft, zoomRight }
    private let bindings: [Key: HIDGameLayout.Marker]
    private let layout: HIDGameLayout
    private let aspect: CGFloat
    private var held = Set<Key>()
    private var fingers = [Finger?](repeating: nil, count: 5)
    private var points = Frame(repeating: nil, count: 5)
    private var zoomRadius: CGFloat = 0.10

    public init(layout: HIDGameLayout, picture: CGSize) {
        self.layout = layout
        var bindings = [Key: HIDGameLayout.Marker]()
        for marker in layout.markers where marker.visible {
            for key in marker.keys { bindings[key] = marker }
        }
        self.bindings = bindings
        aspect = max(1, picture.width / max(1, picture.height))
    }

    private mutating func set(_ finger: Finger, _ point: CGPoint?) {
        let index = fingers.firstIndex(of: finger) ?? fingers.firstIndex(of: nil)
        guard let index else { return }
        fingers[index] = point == nil ? nil : finger
        points[index] = point.map { CGPoint(x: min(1, max(0, $0.x)), y: min(1, max(0, $0.y))) }
    }

    public mutating func key(_ key: Key, down: Bool) -> [Frame] {
        guard let marker = bindings[key] else { return [] }
        guard down != held.contains(key) else { return [] }
        if down { held.insert(key) } else { held.remove(key) }
        let old = points
        var frames = [Frame]()
        if !marker.isStick {
            let pressed = marker.keys.contains(where: held.contains)
            set(.button(marker.id), pressed ? marker.point : nil)
        } else {
            let x: CGFloat = (held.contains(.d) ? 1 : 0) - (held.contains(.a) ? 1 : 0)
            let y: CGFloat = (held.contains(.s) ? 1 : 0) - (held.contains(.w) ? 1 : 0)
            let center = layout[.stick]
            if x == 0 && y == 0 {
                set(.stick, nil)
            } else {
                if !fingers.contains(.stick), fingers.contains(nil) {
                    set(.stick, center)
                    frames.append(points)
                }
                let r = layout.stickRadius / hypot(x, y)
                set(.stick, CGPoint(x: center.x + x * r / aspect, y: center.y + y * r))
            }
        }
        if points != (frames.last ?? old) { frames.append(points) }
        return frames
    }

    /// Mouse motion is coalesced by the window. Re-anchor long swipes so a turn
    /// can continue across the screen edge without releasing movement or actions.
    public mutating func look(dx: CGFloat, dy: CGFloat) -> [Frame] {
        guard layout.isVisible(.look) else { return [] }
        guard dx.isFinite, dy.isFinite, dx != 0 || dy != 0, !fingers.contains(.zoomLeft) else { return [] }
        let camera = Finger.look
        let center = layout[.look]
        var frames = [Frame]()
        if !fingers.contains(camera) {
            guard fingers.contains(nil) else { return [] }
            set(camera, center)
            frames.append(points)
        }
        guard let i = fingers.firstIndex(of: camera), let p = points[i] else { return frames }
        let scale = layout.sensitivity / 520 * (layout.swipeFollowsMouse == true ? -1 : 1)
        let next = CGPoint(x: p.x - dx * scale / aspect, y: p.y - dy * scale)
        set(camera, next)
        frames.append(points)
        if abs(next.x - center.x) > 0.17 || abs(next.y - center.y) > 0.28 || points[i] != next {
            set(camera, nil)
            frames.append(points)
        }
        return frames
    }

    public mutating func zoom(_ delta: CGFloat) -> [Frame] {
        guard layout.isVisible(.look) else { return [] }
        guard delta.isFinite, delta != 0 else { return [] }
        var frames = [Frame]()
        if !fingers.contains(.zoomLeft) {
            frames = endCamera()
            guard fingers.filter({ $0 == nil }).count >= 2 else { return frames }
            zoomRadius = 0.10
            moveZoom()
            frames.append(points)
        }
        zoomRadius = min(0.32, max(0.025, zoomRadius + delta * 0.018))
        moveZoom()
        frames.append(points)
        return frames
    }

    private mutating func moveZoom() {
        let p = layout[.look]
        let x = min(1 - zoomRadius / aspect, max(zoomRadius / aspect, p.x))
        set(.zoomLeft, CGPoint(x: x - zoomRadius / aspect, y: p.y))
        set(.zoomRight, CGPoint(x: x + zoomRadius / aspect, y: p.y))
    }

    public mutating func endCamera() -> [Frame] {
        let old = points
        set(.look, nil)
        set(.zoomLeft, nil)
        set(.zoomRight, nil)
        return old == points ? [] : [points]
    }
}
