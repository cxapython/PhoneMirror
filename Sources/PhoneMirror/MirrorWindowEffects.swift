import AppKit
import Carbon.HIToolbox
import SwiftUI

/// One set of preferences per mirror. Ghost is a temporary overlay, not a
/// destructive change to the user's independent pin/opacity settings.
struct MirrorAppearance: Equatable {
    var pinned = false
    var hiddenTitle = false
    var passThrough = false
    var ghost = false
    var opacity = 100

    var effectiveOpacity: Int { ghost && opacity == 100 ? 65 : opacity }
    var ignoresMouse: Bool { ghost || passThrough }
    var floats: Bool { ghost || pinned }

    mutating func adjust(_ delta: Int) {
        opacity = max(20, min(100, opacity + delta))
    }
}

@MainActor
class MirrorPlaybackWindow: NSWindow {
    let effects = MirrorWindowEffects()
    weak var clipboard: MirrorClipboard?
    var allowsWindowShortcuts: Bool { true }
    var onPassThrough: (() -> Void)?

    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask,
                  backing backingStoreType: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style, backing: backingStoreType, defer: flag)
        effects.window = self
    }

    override var canBecomeKey: Bool { !ignoresMouseEvents && super.canBecomeKey }

    private func handleShortcut(_ event: NSEvent) -> Bool {
        isKeyWindow && !ignoresMouseEvents && allowsWindowShortcuts && attachedSheet == nil
            && !(firstResponder is NSTextView) && (clipboard?.handle(event) == true || effects.handle(event))
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleShortcut(event) || super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        // Option-only shortcuts may arrive as ordinary key downs, depending
        // on the active keyboard layout. The key equivalent consumes them first.
        if event.type == .keyDown && handleShortcut(event) { return }
        super.sendEvent(event)
    }

    override func resignKey() {
        clipboard?.cancelQueuedAction()
        super.resignKey()
    }

    override func close() {
        effects.detach()
        super.close()
    }
}

@MainActor
final class MirrorWindowEffects: ObservableObject {
    fileprivate weak var window: MirrorPlaybackWindow?
    @Published var appearance = MirrorAppearance() {
        didSet { if oldValue != appearance { apply() } }
    }
    private(set) var suspended = false
    private var titleHidden = false

    func toggleGhost() {
        if appearance.ghost { restoreInteraction() }
        else { appearance.ghost = true }
    }

    func restoreInteraction() {
        var next = appearance
        next.ghost = false
        next.passThrough = false
        appearance = next
    }

    func reset() { appearance = MirrorAppearance() }

    func setFullScreen(_ active: Bool) {
        if active { restoreInteraction() }
        suspended = active
        apply()
    }

    func detach() {
        if window?.ignoresMouseEvents == true { MirrorRecoveryKeys.shared.remove(self) }
        window = nil
    }

    func handle(_ event: NSEvent) -> Bool {
        guard !suspended, event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection([.option, .shift, .control, .command])
        guard modifiers == .option || (modifiers == [.option, .shift] && event.keyCode == kVK_ANSI_Equal) else { return false }
        switch Int(event.keyCode) {
        case kVK_ANSI_H: if !event.isARepeat { toggleGhost() }
        case kVK_ANSI_P: if !event.isARepeat { appearance.passThrough.toggle() }
        case kVK_ANSI_Equal, kVK_ANSI_KeypadPlus: appearance.adjust(5)
        case kVK_ANSI_Minus, kVK_ANSI_KeypadMinus: appearance.adjust(-5)
        case kVK_ANSI_0: reset()
        default: return false
        }
        return true
    }

    private func apply() {
        guard let window else { return }
        let style = suspended ? MirrorAppearance() : appearance
        window.alphaValue = CGFloat(style.effectiveOpacity) / 100
        window.level = style.floats ? .floating : .normal
        if titleHidden != style.hiddenTitle {
            titleHidden = style.hiddenTitle
            if titleHidden { window.styleMask.insert(.fullSizeContentView) }
            else { window.styleMask.remove(.fullSizeContentView) }
            window.titleVisibility = titleHidden ? .hidden : .visible
            window.titlebarAppearsTransparent = titleHidden
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(button)?.isHidden = titleHidden
            }
        }
        if window.ignoresMouseEvents != style.ignoresMouse {
            if style.ignoresMouse { window.onPassThrough?() }
            window.ignoresMouseEvents = style.ignoresMouse
            if style.ignoresMouse {
                MirrorRecoveryKeys.shared.add(self)
                if window.isKeyWindow { window.resignKey() }
            } else { MirrorRecoveryKeys.shared.remove(self) }
        }
    }
}

/// Only register the exit keys while a window is unclickable. No keyboard
/// monitor or Accessibility permission is needed. The menu bar always works
/// even when another application has already registered the key.
@MainActor
private final class MirrorRecoveryKeys {
    static let shared = MirrorRecoveryKeys()
    nonisolated private static let signature: OSType = 0x504d4753 // PMGS
    private struct Entry { weak var effects: MirrorWindowEffects? }
    private var stack: [Entry] = []
    private var keys: [Int: EventHotKeyRef] = [:]
    private var handler: EventHandlerRef?

    private init() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == MirrorRecoveryKeys.signature else { return OSStatus(eventNotHandledErr) }
            let code = Int(id.id)
            DispatchQueue.main.async { MirrorRecoveryKeys.shared.recover(code) }
            return noErr
        }, 1, &spec, nil, &handler)
    }

    func add(_ effects: MirrorWindowEffects) {
        stack.append(Entry(effects: effects))
        updateKeys()
    }

    func remove(_ effects: MirrorWindowEffects) {
        stack.removeAll { $0.effects == nil || $0.effects === effects }
        updateKeys()
    }

    private func updateKeys() {
        guard handler != nil else { return }
        let windows = stack.compactMap(\.effects)
        var needed: Set<Int> = windows.isEmpty ? [] : [kVK_ANSI_0]
        for item in windows { needed.insert(item.appearance.ghost ? kVK_ANSI_H : kVK_ANSI_P) }
        for code in Set(keys.keys).subtracting(needed) {
            if let key = keys.removeValue(forKey: code) { UnregisterEventHotKey(key) }
        }
        for code in needed where keys[code] == nil {
            var key: EventHotKeyRef?
            let id = EventHotKeyID(signature: Self.signature, id: UInt32(code))
            if RegisterEventHotKey(UInt32(code), UInt32(optionKey), id, GetApplicationEventTarget(), 0, &key) == noErr {
                keys[code] = key
            }
        }
    }

    private func recover(_ code: Int) {
        let target = stack.compactMap(\.effects).last { item in
            code == kVK_ANSI_0 || item.appearance.ghost == (code == kVK_ANSI_H)
        }
        guard let target else { return }
        if code == kVK_ANSI_0 { target.reset() } else { target.restoreInteraction() }
        NSApp.activate(ignoringOtherApps: true)
        target.window?.makeKeyAndOrderFront(nil)
    }
}

struct MirrorWindowButtons: View {
    @ObservedObject var effects: MirrorWindowEffects
    @State private var showing = false

    var body: some View {
        Button { effects.appearance.pinned.toggle() } label: {
            Image(systemName: effects.appearance.floats ? "pin.fill" : "pin")
        }.help("窗口置顶").accessibilityLabel("窗口置顶")
        Button { showing.toggle() } label: {
            Image(systemName: "square.on.square.dashed")
        }
        .help("窗口设置 · 幽灵模式、透明度和鼠标穿透")
        .accessibilityLabel("窗口设置")
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    Text("窗口设置").font(.headline)
                    Spacer()
                    Button("恢复默认") { effects.reset() }.buttonStyle(.link)
                }
                HStack {
                    Text("不透明度")
                    Spacer()
                    Text("\(effects.appearance.opacity)%").monospacedDigit().foregroundStyle(.secondary)
                }
                Slider(value: Binding(get: { Double(effects.appearance.opacity) },
                                      set: { effects.appearance.opacity = Int($0.rounded()) }), in: 20...100, step: 5)
                    .accessibilityLabel("不透明度")
                Toggle("窗口置顶", isOn: $effects.appearance.pinned)
                Toggle("隐藏标题栏", isOn: $effects.appearance.hiddenTitle)
                Divider()
                Button {
                    showing = false
                    effects.appearance.passThrough = true
                } label: { row("鼠标穿透", "cursorarrow.rays", "⌥P") }
                Button {
                    showing = false
                    effects.toggleGhost()
                } label: { row("幽灵模式", "square.stack.3d.up", "⌥H") }
                .buttonStyle(.borderedProminent)
                Text("幽灵模式将置顶并穿透，不透明度为 \(effects.appearance.opacity == 100 ? 65 : effects.appearance.opacity)%。再按对应快捷键退出，或从菜单栏恢复投屏窗口。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.switch).controlSize(.small).padding(16).frame(width: 268)
        }
    }

    private func row(_ text: String, _ icon: String, _ shortcut: String) -> some View {
        HStack { Label(text, systemImage: icon); Spacer(); Text(shortcut).monospaced() }
            .frame(maxWidth: .infinity).padding(.vertical, 3)
    }
}
