import AppKit
import MirrorCore
import AVFoundation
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
    @Published private(set) var profile = "原神"
    @Published private(set) var names = ["原神"]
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
        load(defaults.string(forKey: lastKey) ?? "原神")
    }

    func useScope(_ scope: String) {
        guard mode == .idle, self.scope != scope else { return }
        self.scope = scope
        load(defaults.string(forKey: lastKey) ?? "原神")
    }

    // The iPhone HUD is inset from the screen edges. Leave saved profiles intact.
    var defaultLayout: HIDGameLayout {
        var preset = HIDGameLayout()
        guard scope == "hid" else { return preset }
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

    private func load(_ name: String) {
        names = Set(profiles.keys).union(["原神"]).sorted()
        profile = names.contains(name) ? name : "原神"
        layout = profiles[profile].flatMap { try? JSONDecoder().decode(HIDGameLayout.self, from: $0) } ?? defaultLayout
        message = nil
    }

    func setVisible(_ visible: Bool, for target: HIDGameLayout.Target) {
        layout.setVisible(visible, for: target)
        save()
    }

    func save() {
        guard let data = try? JSONEncoder().encode(layout) else { return }
        var all = profiles
        all[profile] = data
        defaults.set(all, forKey: layoutsKey)
        defaults.set(profile, forKey: lastKey)
        names = all.keys.sorted()
    }

    func select(_ name: String) {
        save()
        load(name)
        defaults.set(profile, forKey: lastKey)
    }

    func duplicate(as name: String) {
        let trimmed = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))
        guard !trimmed.isEmpty, !names.contains(trimmed) else { return }
        save()
        profile = trimmed
        save()
    }

    func edit(using controller: any GameTouchSink) {
        guard mode == .idle else { return }
        controller.cancelInput()
        load(profile)
        mode = .editing
    }

    func start(using controller: any GameTouchSink, size: CGSize) {
        guard mode != .playing, size.width > size.height, NSApp.isActive else { return }
        if mode == .editing { save() } else { load(profile) }
        controller.cancelInput()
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
        if mode == .editing { save() }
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
            // On iPhone, Genshin turns the camera in the direction of the swipe.
            // The generic gesture instead drags the scene opposite to the mouse.
            let direction: CGFloat = scope == "hid" && profile == "原神" ? -1 : 1
            frames = input?.look(dx: delta.x * direction, dy: delta.y * direction) ?? []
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

    // Physical positions keep WASD usable with a Chinese input source active.
    private static let keys: [UInt16: HIDGameInput.Key] = [
        13: .w, 0: .a, 1: .s, 2: .d, 49: .space, 14: .e, 12: .q, 3: .f,
        18: .one, 19: .two, 20: .three, 21: .four, 46: .m, 11: .b, 8: .c
    ]

    func handle(_ event: NSEvent) -> Bool {
        guard mode == .playing else { return false }
        let key: HIDGameInput.Key
        let down: Bool
        switch event.type {
        case .keyDown, .keyUp:
            if event.keyCode == 53 { exit(); return true }
            if event.modifierFlags.contains(.command) { exit(); return false }
            guard let mapped = Self.keys[event.keyCode], !event.isARepeat else { return true }
            key = mapped
            down = event.type == .keyDown
        case .flagsChanged:
            guard event.keyCode == 56 || event.keyCode == 60 else { return false }
            key = .shift
            down = event.modifierFlags.contains(.shift)
        case .leftMouseDown, .leftMouseUp:
            key = .leftMouse
            down = event.type == .leftMouseDown
        case .rightMouseDown, .rightMouseUp:
            key = .rightMouse
            down = event.type == .rightMouseDown
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            delta.x += event.deltaX
            delta.y += event.deltaY
            return true
        case .scrollWheel:
            if event.momentumPhase.isEmpty { scroll += event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.1 : 1) }
            return true
        default: return false
        }
        let frames = input?.key(key, down: down) ?? []
        deliver(frames)
        return true
    }
}

/// The overlay and the event surface use the same aspect-fit rectangle. Black
/// bars never become part of the saved control coordinates.
struct GameLayoutOverlay: View {
    @ObservedObject var game: MirrorGameMode
    let picture: CGSize
    @State private var moving: HIDGameLayout.Target?

    var body: some View {
        GeometryReader { proxy in
            let rect = AVMakeRect(aspectRatio: picture, insideRect: CGRect(origin: .zero, size: proxy.size))
            let radius = game.layout.stickRadius * rect.height
            let stick = game.layout[.stick]
            if game.layout.isVisible(.stick) {
                Circle().stroke(.cyan.opacity(0.85), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    .frame(width: radius * 2, height: radius * 2)
                    .position(x: rect.minX + stick.x * rect.width, y: rect.minY + stick.y * rect.height)
                    .allowsHitTesting(false)
            }
            ForEach(HIDGameLayout.Target.allCases.filter(game.layout.isVisible), id: \.self) { target in
                let p = game.layout[target]
                let tint: Color = (target == .stick || target == .look) ? .cyan : .white
                let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
                Text(target.label).font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(moving == target ? .black : tint)
                    .padding(.horizontal, 6).frame(minWidth: 27, minHeight: 27)
                    .background(moving == target ? Color.cyan : .black.opacity(0.64), in: shape)
                    .overlay(shape.strokeBorder(tint, lineWidth: 1.4))
                    .shadow(radius: 3).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("game.picture"))
                        .onChanged { drag in
                            guard rect.width > 0, rect.height > 0 else { return }
                            moving = target
                            game.layout[target] = CGPoint(x: (drag.location.x - rect.minX) / rect.width,
                                                          y: (drag.location.y - rect.minY) / rect.height)
                        }
                        .onEnded { _ in moving = nil; game.save() })
                    .contextMenu {
                        Button("隐藏「\(target.label)」") { game.setVisible(false, for: target) }
                    }
                    .position(x: rect.minX + rect.width * p.x, y: rect.minY + rect.height * p.y)
                    .zIndex(moving == target ? 1 : 0)
            }
        }
        .coordinateSpace(name: "game.picture")
    }
}

struct GameEditorBar: View {
    @ObservedObject var game: MirrorGameMode
    let start: () -> Void
    @State private var adding = false
    @State private var name = ""
    @State private var resetting = false

    var body: some View {
        VStack(spacing: 7) {
            HStack {
                Picker("布局", selection: Binding(get: { game.profile }, set: game.select)) {
                    ForEach(game.names, id: \.self) { Text($0).tag($0) }
                }.labelsHidden().frame(width: 102)
                Button { name = ""; adding = true } label: { Image(systemName: "plus") }
                    .help("复制为新游戏布局")
                Text("灵敏度")
                Slider(value: $game.layout.sensitivity, in: 0.25...3).frame(maxWidth: 130)
                Text(String(format: "%.2f×", game.layout.sensitivity)).monospacedDigit()
                Text("摇杆半径")
                Slider(value: $game.layout.stickRadius, in: 0.04...0.22).frame(maxWidth: 120)
                Button("重置") { resetting = true }
            }
            HStack {
                Menu {
                    ForEach(HIDGameLayout.Target.allCases, id: \.self) { target in
                        Toggle(target.label, isOn: Binding(get: { game.layout.isVisible(target) },
                                                           set: { game.setVisible($0, for: target) }))
                    }
                } label: { Label("显示键位", systemImage: "eye") }
                .fixedSize().help("取消勾选可隐藏并停用键位，重新勾选恢复原位置。")
                Text(game.message ?? "拖动对齐，右键隐藏。Esc 释放鼠标。")
                    .foregroundStyle(.secondary).font(.caption)
                Spacer()
                Button("保存并关闭") { game.exit() }
                Button("开始游戏", action: start).buttonStyle(.borderedProminent)
            }
        }
        .controlSize(.small).padding(.horizontal, 12).padding(.vertical, 9)
        .alert("复制当前布局", isPresented: $adding) {
            TextField("游戏名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") { game.duplicate(as: name) }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || game.names.contains(String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))))
        }
        .alert("重置「\(game.profile)」的键位和灵敏度？", isPresented: $resetting) {
            Button("取消", role: .cancel) {}
            Button("重置", role: .destructive) { game.layout = game.defaultLayout; game.save() }
        }
    }
}
