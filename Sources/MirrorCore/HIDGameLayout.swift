import Foundation

/// Normalized positions in the displayed picture, before digitizer rotation.
public struct HIDGameLayout: Codable, Equatable, Sendable {
    public enum Target: String, CaseIterable, Codable, Sendable {
        case stick, look, attack, dash, jump, skill, burst, interact
        case one, two, three, four, map, bag, party

        fileprivate var keys: [HIDGameInput.Key] {
            switch self {
            case .stick: return [.w, .a, .s, .d]
            case .look: return []
            case .attack: return [.leftMouse]
            case .dash: return [.shift, .rightMouse]
            case .jump: return [.space]
            case .skill: return [.e]
            case .burst: return [.q]
            case .interact: return [.f]
            case .one: return [.one]
            case .two: return [.two]
            case .three: return [.three]
            case .four: return [.four]
            case .map: return [.m]
            case .bag: return [.b]
            case .party: return [.c]
            }
        }

        public var label: String { Marker(target: self).label }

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

    public struct Marker: Identifiable, Codable, Equatable, Sendable {
        public let id: String
        public fileprivate(set) var keys: [HIDGameInput.Key]
        public fileprivate(set) var point: CGPoint
        public fileprivate(set) var visible: Bool
        public var isStick: Bool { id == Target.stick.rawValue }
        public var isLook: Bool { id == Target.look.rawValue }
        public var isButton: Bool { !isStick && !isLook }
        public var label: String {
            if isStick { return "WASD" }
            if isLook { return "视角" }
            return keys.map(\.label).joined(separator: "/")
        }

        fileprivate init(target: Target) {
            id = target.rawValue
            keys = target.keys
            point = target.initial
            visible = true
        }

        fileprivate init(key: HIDGameInput.Key, point: CGPoint) {
            id = UUID().uuidString
            keys = [key]
            self.point = point
            visible = true
        }
    }

    public enum LayoutError: LocalizedError {
        case conflict(HIDGameInput.Key, String), invalid, full, version

        public var errorDescription: String? {
            switch self {
            case let .conflict(key, owner): return "\(key.label) 已被「\(owner)」占用，请先改绑或隐藏它。"
            case .invalid: return "键位、坐标或灵敏度无效。"
            case .full: return "最多保存 64 个按键，请先删除不用的键位。"
            case .version: return "不支持此脚本版本。"
            }
        }
    }

    // Old layouts chose the swipe direction by platform and profile name.
    public var swipeFollowsMouse: Bool?
    public var sensitivity: CGFloat = 1
    public var stickRadius: CGFloat = 0.115 // fraction of the picture height
    public private(set) var markers: [Marker]
    public init(blank: Bool = false) {
        if blank {
            markers = [Marker(target: .stick), Marker(target: .look)]
            markers[0].visible = false
            markers[1].visible = false
        } else {
            markers = Target.allCases.map(Marker.init(target:))
        }
    }

    public func isVisible(_ target: Target) -> Bool {
        markers.contains { $0.id == target.rawValue && $0.visible }
    }

    public mutating func setVisible(_ visible: Bool, for target: Target) {
        try? setVisible(visible, id: target.rawValue)
    }

    public subscript(_ target: Target) -> CGPoint {
        get { markers.first { $0.id == target.rawValue }?.point ?? target.initial }
        set { move(target.rawValue, to: newValue) }
    }

    public mutating func move(_ id: String, to point: CGPoint) {
        guard point.x.isFinite, point.y.isFinite, let i = markers.firstIndex(where: { $0.id == id }) else { return }
        markers[i].point = CGPoint(x: min(1, max(0, point.x)), y: min(1, max(0, point.y)))
    }

    private func check(_ key: HIDGameInput.Key, excluding id: String?) throws {
        if let owner = markers.first(where: { $0.visible && $0.id != id && $0.keys.contains(key) }) {
            throw LayoutError.conflict(key, owner.label)
        }
    }

    public mutating func setVisible(_ visible: Bool, id: String) throws {
        guard let i = markers.firstIndex(where: { $0.id == id }) else { throw LayoutError.invalid }
        if visible {
            for key in markers[i].keys { try check(key, excluding: id) }
        }
        markers[i].visible = visible
    }

    public mutating func bind(_ key: HIDGameInput.Key, at point: CGPoint, replacing id: String? = nil) throws {
        guard Self.valid(point) else { throw LayoutError.invalid }
        try check(key, excluding: id)
        if let id {
            guard let i = markers.firstIndex(where: { $0.id == id && $0.isButton }) else { throw LayoutError.invalid }
            markers[i].keys = [key]
        } else {
            guard markers.count < 66 else { throw LayoutError.full }
            markers.append(Marker(key: key, point: point))
        }
    }

    public mutating func remove(_ id: String) {
        markers.removeAll { $0.id == id && $0.isButton }
    }

    private static func valid(_ point: CGPoint) -> Bool {
        (0...1).contains(point.x) && (0...1).contains(point.y)
    }

    private enum CodingKeys: String, CodingKey { case version, markers, sensitivity, stickRadius, swipeFollowsMouse, positions, hidden }

    public init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        swipeFollowsMouse = try data.decodeIfPresent(Bool.self, forKey: .swipeFollowsMouse)
        sensitivity = try data.decode(CGFloat.self, forKey: .sensitivity)
        stickRadius = try data.decode(CGFloat.self, forKey: .stickRadius)
        guard (0.25...3).contains(sensitivity), (0.04...0.22).contains(stickRadius) else { throw LayoutError.invalid }
        if !data.contains(.version) && !data.contains(.markers) {
            // Before v2, only moved targets had coordinates. Missing hidden meant all enabled.
            let positions = try data.decode([String: CGPoint].self, forKey: .positions)
            for (id, point) in positions {
                guard let target = Target(rawValue: id), Self.valid(point) else { throw LayoutError.invalid }
                self[target] = point
            }
            for target in try data.decodeIfPresent(Set<Target>.self, forKey: .hidden) ?? [] {
                setVisible(false, for: target)
            }
            return
        }
        guard try data.decode(Int.self, forKey: .version) == 2 else { throw LayoutError.version }
        markers = try data.decode([Marker].self, forKey: .markers)
        guard markers.count <= 66 else { throw LayoutError.full }
        guard markers.contains(where: \.isStick), markers.contains(where: \.isLook),
              Set(markers.map(\.id)).count == markers.count else { throw LayoutError.invalid }
        for marker in markers {
            guard Self.valid(marker.point), Target(rawValue: marker.id) != nil || UUID(uuidString: marker.id) != nil,
                  Set(marker.keys).count == marker.keys.count else { throw LayoutError.invalid }
            if marker.isButton {
                guard (1...2).contains(marker.keys.count) else { throw LayoutError.invalid }
            } else if marker.keys != (marker.isStick ? Target.stick.keys : Target.look.keys) {
                throw LayoutError.invalid
            }
            if marker.visible {
                for key in marker.keys { try check(key, excluding: marker.id) }
            }
        }
    }

    public func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: CodingKeys.self)
        try data.encode(2, forKey: .version)
        try data.encode(markers, forKey: .markers)
        try data.encodeIfPresent(swipeFollowsMouse, forKey: .swipeFollowsMouse)
        try data.encode(sensitivity, forKey: .sensitivity)
        try data.encode(stickRadius, forKey: .stickRadius)
    }
}
