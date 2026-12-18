import AppKit
import MirrorCore
import SwiftUI

@MainActor
protocol GameTouchSink: AnyObject {
    func sendGameFrame(_ frame: HIDGameInput.Frame) -> Bool
    func cancelInput()
}

extension IOSHIDControl: GameTouchSink {}
extension AndroidMirrorSession: GameTouchSink {}

/// Owned by one mirror. Only its key window forwards local events.
@MainActor
final class MirrorGameMode: ObservableObject {
    enum Mode { case idle, editing, playing }
    @Published private(set) var mode = Mode.idle
    @Published var layout = HIDGameLayout()
    static let preset = "原神"
    @Published private(set) var profile = preset
    @Published private(set) var names = [preset]
    struct Capture {
        let point: CGPoint
        let marker: HIDGameLayout.Marker?
    }
    @Published private(set) var capture: Capture?
    @Published private(set) var message: String?
    private weak var sink: (any GameTouchSink)?
    private var input: HIDGameInput?
    private var ticker: Task<Void, Never>?
    private var delta = CGPoint.zero
    private var scroll: CGFloat = 0
    private var liftAt: ContinuousClock.Instant?
    private let defaults: UserDefaults
    private var scope: String
    private var layoutsKey: String { "mirror.\(scope).game.layouts.v1" }
    private var lastKey: String { "mirror.\(scope).game.last" }
    private var cursorLocked = false

    private var profiles: [String: Data] { defaults.dictionary(forKey: layoutsKey) as? [String: Data] ?? [:] }

    init(scope: String = "hid", defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.scope = scope
        load(defaults.string(forKey: lastKey) ?? Self.preset)
    }

    func useScope(_ scope: String) {
        guard mode == .idle, self.scope != scope else { return }
        self.scope = scope
        load(defaults.string(forKey: lastKey) ?? Self.preset)
    }

    // The iPhone HUD is inset from the screen edges. Leave saved profiles intact.
    var defaultLayout: HIDGameLayout {
        var preset = HIDGameLayout()
        guard scope == "hid" else { return preset }
        preset.swipeFollowsMouse = true
        preset[.stick] = CGPoint(x: 0.194, y: 0.765)
        preset[.jump] = CGPoint(x: 0.855, y: 0.660)
        preset[.attack] = CGPoint(x: 0.785, y: 0.757)
        preset[.dash] = CGPoint(x: 0.855, y: 0.864)
        preset[.skill] = CGPoint(x: 0.703, y: 0.864)
        preset[.burst] = CGPoint(x: 0.632, y: 0.892)
        preset[.interact] = CGPoint(x: 0.645, y: 0.497)
        preset[.one] = CGPoint(x: 0.885, y: 0.218)
        preset[.two] = CGPoint(x: 0.885, y: 0.323)
        preset[.three] = CGPoint(x: 0.885, y: 0.430)
        preset[.map] = CGPoint(x: 0.156, y: 0.140)
        preset[.bag] = CGPoint(x: 0.863, y: 0.055)
        preset[.party] = CGPoint(x: 0.906, y: 0.055)
        preset.setVisible(false, for: .four)
        return preset
    }

    private func profileNames(_ all: [String: Data]) -> [String] {
        [Self.preset] + all.keys.filter { $0 != Self.preset }.sorted()
    }

    private func load(_ name: String) {
        let all = profiles
        names = profileNames(all)
        profile = names.contains(name) ? name : Self.preset
        layout = all[profile].flatMap { try? JSONDecoder().decode(HIDGameLayout.self, from: $0) } ?? defaultLayout
        if layout.swipeFollowsMouse == nil, scope == "hid", profile == Self.preset {
            layout.swipeFollowsMouse = true
        }
        cancelCapture()
    }

    func beginCapture(at point: CGPoint, replacing marker: HIDGameLayout.Marker? = nil) {
        guard mode == .editing, marker?.isButton != false else { return }
        capture = Capture(point: point, marker: marker)
        message = nil
    }

    func cancelCapture() {
        capture = nil
        message = nil
    }

    func bind(_ key: HIDGameInput.Key) {
        guard let capture else { return }
        do {
            try layout.bind(key, at: capture.point, replacing: capture.marker?.id)
            cancelCapture()
            save()
        } catch { message = error.localizedDescription }
    }

    func remove(_ id: String) {
        layout.remove(id)
        cancelCapture()
        save()
    }

    func setVisible(_ visible: Bool, for target: HIDGameLayout.Target) {
        setVisible(visible, id: target.rawValue)
    }

    func setVisible(_ visible: Bool, id: String) {
        do {
            try layout.setVisible(visible, id: id)
            message = nil
            save()
        } catch { message = error.localizedDescription }
    }

    private func persist(_ all: [String: Data], selecting name: String) {
        defaults.set(all, forKey: layoutsKey)
        defaults.set(name, forKey: lastKey)
        names = profileNames(all)
        profile = name
    }

    func save() {
        guard let data = try? JSONEncoder().encode(layout) else { return }
        var all = profiles
        all[profile] = data
        persist(all, selecting: profile)
    }

    func select(_ name: String) {
        guard names.contains(name), name != profile else { return }
        save()
        load(name)
        defaults.set(profile, forKey: lastKey)
    }

    func nameError(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.count > 32 || trimmed.utf8.count > 160 ||
            trimmed.rangeOfCharacter(from: .controlCharacters) != nil { return "请输入 1 到 32 个字符的名称。" }
        return names.contains(trimmed) ? "已有同名脚本，请换一个名称。" : nil
    }

    private func create(_ newLayout: HIDGameLayout, as name: String) {
        guard nameError(name) == nil else { return }
        save()
        cancelCapture()
        profile = name.trimmingCharacters(in: .whitespacesAndNewlines)
        layout = newLayout
        save()
    }

    func newBlank(as name: String) { create(HIDGameLayout(blank: true), as: name) }
    func duplicate(as name: String) { create(layout, as: name) }

    func rename(to name: String) {
        guard profile != Self.preset, nameError(name) == nil, let data = try? JSONEncoder().encode(layout) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var all = profiles
        all.removeValue(forKey: profile)
        all[trimmed] = data
        persist(all, selecting: trimmed)
        cancelCapture()
    }

    func deleteProfile() {
        guard profile != Self.preset else { return }
        var all = profiles
        all.removeValue(forKey: profile)
        persist(all, selecting: Self.preset)
        load(Self.preset)
    }

    func restorePreset() {
        guard profile == Self.preset else { return }
        layout = defaultLayout
        cancelCapture()
        save()
    }

    static let scriptByteLimit = 256 * 1024

    private enum ScriptError: LocalizedError {
        case tooLarge, invalidName
        var errorDescription: String? {
            switch self {
            case .tooLarge: return "脚本文件不能超过 256 KiB。"
            case .invalidName: return "脚本名称无效，请使用 1 到 32 个字符。"
            }
        }
    }

    private struct Script: Codable {
        let name: String
        let layout: HIDGameLayout
    }

    func exportScript() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Script(name: profile, layout: layout))
    }

    func importFile(at url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.scriptByteLimit + 1) ?? Data()
        try importScript(data, fallbackName: url.deletingPathExtension().lastPathComponent)
    }

    func importScript(_ data: Data, fallbackName: String = "导入的布局") throws {
        guard data.count <= Self.scriptByteLimit else { throw ScriptError.tooLarge }
        let decoder = JSONDecoder()
        let script: Script
        do {
            script = try decoder.decode(Script.self, from: data)
        } catch DecodingError.keyNotFound(let key, let context) where context.codingPath.isEmpty && key.stringValue == "name" {
            // Older copies of the per-profile data have no script envelope.
            script = Script(name: fallbackName, layout: try decoder.decode(HIDGameLayout.self, from: data))
        }
        let base = script.name.trimmingCharacters(in: .whitespacesAndNewlines)
        var name = base
        var suffix = 2
        while names.contains(name) {
            let tail = " (\(suffix))"
            name = String(base.prefix(32 - tail.count)) + tail
            suffix += 1
        }
        guard nameError(name) == nil else { throw ScriptError.invalidName }
        create(script.layout, as: name)
    }

    func edit(using controller: any GameTouchSink) {
        guard mode == .idle else { return }
        controller.cancelInput()
        load(profile)
        mode = .editing
    }

    func start(using controller: any GameTouchSink, size: CGSize) {
        guard capture == nil, mode != .playing, size.width > size.height, NSApp.isActive else { return }
        if mode == .editing { save() } else { load(profile) }
        controller.cancelInput()
        guard layout.markers.contains(where: \.visible) else {
            mode = .editing
            message = "请先点击画面添加按键，或启用摇杆、视角。"
            return
        }
        guard CGAssociateMouseAndMouseCursorPosition(0) == .success else {
            mode = .editing
            message = "鼠标未锁定，请回到投屏窗口重试。"
            return
        }
        cursorLocked = true
        NSCursor.hide()
        attachInput(controller, size: size)
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(16))
                guard !Task.isCancelled else { return }
                self?.flushMotion()
            }
        }
    }

    // Keep event routing independent of AppKit cursor capture and the motion timer.
    func attachInput(_ controller: any GameTouchSink, size: CGSize) {
        sink = controller
        input = HIDGameInput(layout: layout, picture: size)
        mode = .playing
    }

    // A 180° flip does not resize the USB frame. The controller has lifted
    // the previous contacts; discard queued motion without unlocking the mouse.
    func resetAfterRotation(size: CGSize) {
        guard mode == .playing else { return }
        input = HIDGameInput(layout: layout, picture: size)
        delta = .zero
        scroll = 0
        liftAt = nil
    }

    func exit() {
        if mode == .editing { cancelCapture(); save() }
        guard mode != .idle else { return }
        ticker?.cancel()
        ticker = nil
        if mode == .playing {
            if cursorLocked {
                CGAssociateMouseAndMouseCursorPosition(1)
                NSCursor.unhide()
                cursorLocked = false
            }
            sink?.cancelInput()
        }
        sink = nil
        input = nil
        liftAt = nil
        delta = .zero
        scroll = 0
        mode = .idle
    }

    private func deliver(_ frames: [HIDGameInput.Frame]) {
        for frame in frames {
            guard sink?.sendGameFrame(frame) == true else { exit(); return }
        }
    }

    func flushMotion() {
        var frames = [HIDGameInput.Frame]()
        if scroll != 0 {
            frames = input?.zoom(scroll) ?? []
            liftAt = .now + .milliseconds(150)
        } else if delta != .zero {
            frames = input?.look(dx: delta.x, dy: delta.y) ?? []
            if !frames.isEmpty { liftAt = .now + .milliseconds(95) }
        }
        if let deadline = liftAt, ContinuousClock.now >= deadline {
            frames += input?.endCamera() ?? []
            liftAt = nil
        }
        delta = .zero
        scroll = 0
        deliver(frames)
    }

    func handle(_ event: NSEvent) -> Bool {
        if mode == .editing, capture != nil {
            switch event.type {
            case .keyDown:
                guard !event.modifierFlags.contains(.command) else { return false }
                if event.keyCode == 53 { cancelCapture(); return true }
                if event.isARepeat { return true }
            case .flagsChanged:
                guard let (key, down) = GameKeyEvent.input(event), down else { return false }
                bind(key)
                return true
            default: return false // Only the picture accepts mouse buttons; keep the toolbar usable.
            }
            if let (key, _) = GameKeyEvent.input(event) { bind(key) }
            else { message = "暂不支持此键，请换一个键。" }
            return true
        }
        guard mode == .playing else { return false }
        switch event.type {
        case .keyDown, .keyUp:
            if event.keyCode == 53 { exit(); return true }
            if event.modifierFlags.contains(.command) { exit(); return false }
            if event.isARepeat { return true }
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            delta.x += event.deltaX
            delta.y += event.deltaY
            return true
        case .scrollWheel:
            if event.momentumPhase.isEmpty { scroll += event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.1 : 1) }
            return true
        default: break
        }
        guard let (key, down) = GameKeyEvent.input(event) else {
            return event.type == .keyDown || event.type == .keyUp
        }
        let frames = input?.key(key, down: down) ?? []
        deliver(frames)
        return true
    }
}
