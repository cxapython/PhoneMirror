import Foundation

/// Normalized positions in the displayed picture, before digitizer rotation.
public struct HIDGameLayout: Codable, Equatable, Sendable {
    public enum Target: String, CaseIterable, Codable, Sendable {
        case stick, look, attack, dash, jump, skill, burst, interact
        case one, two, three, four, map, bag, party

        public var label: String {
            switch self {
            case .stick: return "WASD"
            case .look: return "视角"
            case .attack: return "左键"
            case .dash: return "⇧/右键"
            case .jump: return "空格"
            case .skill: return "E"
            case .burst: return "Q"
            case .interact: return "F"
            case .one: return "1"
            case .two: return "2"
            case .three: return "3"
            case .four: return "4"
            case .map: return "M"
            case .bag: return "B"
            case .party: return "C"
            }
        }

        var initial: CGPoint {
            switch self {
            case .stick: return CGPoint(x: 0.148, y: 0.772)
            case .look: return CGPoint(x: 0.60, y: 0.46)
            case .attack: return CGPoint(x: 0.87, y: 0.815)
            case .dash: return CGPoint(x: 0.938, y: 0.89)
            case .jump: return CGPoint(x: 0.945, y: 0.708)
            case .skill: return CGPoint(x: 0.795, y: 0.883)
            case .burst: return CGPoint(x: 0.733, y: 0.815)
            case .interact: return CGPoint(x: 0.694, y: 0.57)
            case .one: return CGPoint(x: 0.914, y: 0.215)
            case .two: return CGPoint(x: 0.914, y: 0.33)
            case .three: return CGPoint(x: 0.914, y: 0.445)
            case .four: return CGPoint(x: 0.914, y: 0.56)
            case .map: return CGPoint(x: 0.098, y: 0.135)
            case .bag: return CGPoint(x: 0.875, y: 0.068)
            case .party: return CGPoint(x: 0.943, y: 0.068)
            }
        }
    }

    public var sensitivity: CGFloat = 1
    public var stickRadius: CGFloat = 0.115 // fraction of the picture height
    private var positions: [String: CGPoint] = [:]
    // Absent in existing saved layouts. Hiding a key never discards its position.
    private var hidden: Set<Target>?
    public init() {}

    public func isVisible(_ target: Target) -> Bool { hidden?.contains(target) != true }

    public mutating func setVisible(_ visible: Bool, for target: Target) {
        var keys = hidden ?? []
        if visible { keys.remove(target) } else { keys.insert(target) }
        hidden = keys.isEmpty ? nil : keys
    }

    public subscript(_ target: Target) -> CGPoint {
        get { positions[target.rawValue] ?? target.initial }
        set {
            guard newValue.x.isFinite, newValue.y.isFinite else { return }
            positions[target.rawValue] = CGPoint(x: min(1, max(0, newValue.x)), y: min(1, max(0, newValue.y)))
        }
    }
}

/// Pure input state. Each update is a full five-slot snapshot, including explicit
/// vacancies. The helper compares adjacent snapshots to lift only missing IDs.
public struct HIDGameInput {
    public typealias Frame = [CGPoint?]
    public enum Key: Hashable {
        case w, a, s, d, leftMouse, rightMouse, shift, space, e, q, f, one, two, three, four, m, b, c

        var action: HIDGameLayout.Target? {
            switch self {
            case .w, .a, .s, .d: return nil
            case .leftMouse: return .attack
            case .rightMouse, .shift: return .dash
            case .space: return .jump
            case .e: return .skill
            case .q: return .burst
            case .f: return .interact
            case .one: return .one
            case .two: return .two
            case .three: return .three
            case .four: return .four
            case .m: return .map
            case .b: return .bag
            case .c: return .party
            }
        }
    }

    private enum Finger: Equatable { case target(HIDGameLayout.Target), zoomLeft, zoomRight }
    private let layout: HIDGameLayout
    private let aspect: CGFloat
    private var held = Set<Key>()
    private var fingers = [Finger?](repeating: nil, count: 5)
    private var points = Frame(repeating: nil, count: 5)
    private var zoomRadius: CGFloat = 0.10

    public init(layout: HIDGameLayout, picture: CGSize) {
        self.layout = layout
        aspect = max(1, picture.width / max(1, picture.height))
    }

    private mutating func set(_ finger: Finger, _ point: CGPoint?) {
        let index = fingers.firstIndex(of: finger) ?? fingers.firstIndex(of: nil)
        guard let index else { return }
        fingers[index] = point == nil ? nil : finger
        points[index] = point.map { CGPoint(x: min(1, max(0, $0.x)), y: min(1, max(0, $0.y))) }
    }

    public mutating func key(_ key: Key, down: Bool) -> [Frame] {
        guard layout.isVisible(key.action ?? .stick) else { return [] }
        guard down != held.contains(key) else { return [] }
        if down { held.insert(key) } else { held.remove(key) }
        let old = points
        var frames = [Frame]()
        if let action = key.action {
            let pressed = held.contains { $0.action == action }
            set(.target(action), pressed ? layout[action] : nil)
        } else {
            let x: CGFloat = (held.contains(.d) ? 1 : 0) - (held.contains(.a) ? 1 : 0)
            let y: CGFloat = (held.contains(.s) ? 1 : 0) - (held.contains(.w) ? 1 : 0)
            let center = layout[.stick]
            if x == 0 && y == 0 {
                set(.target(.stick), nil)
            } else {
                if !fingers.contains(.target(.stick)), fingers.contains(nil) {
                    set(.target(.stick), center)
                    frames.append(points)
                }
                let r = layout.stickRadius / hypot(x, y)
                set(.target(.stick), CGPoint(x: center.x + x * r / aspect, y: center.y + y * r))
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
        let camera = Finger.target(.look)
        let center = layout[.look]
        var frames = [Frame]()
        if !fingers.contains(camera) {
            guard fingers.contains(nil) else { return [] }
            set(camera, center)
            frames.append(points)
        }
        guard let i = fingers.firstIndex(of: camera), let p = points[i] else { return frames }
        let scale = layout.sensitivity / 520
        // Drag the scene opposite the desired camera motion.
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
        set(.target(.look), nil)
        set(.zoomLeft, nil)
        set(.zoomRight, nil)
        return old == points ? [] : [points]
    }
}
