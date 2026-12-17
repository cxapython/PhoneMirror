import MirrorCore
import AppKit
import SwiftUI

/// The application, not the management view, owns the windows and their cleanup.
@MainActor
final class LocalMirrors {
    private var android = [Device.ID: AndroidMirrorWindow]()
    private var ios = [Device.ID: IOSMirrorWindow]()
    private var closing = [Device.ID: (UUID, Task<Void, Never>)]()
    private var cascade = NSPoint.zero

    func show(_ device: Device, using model: DeviceModel, app: String? = nil, wireless: Bool = false) {
        guard device.connection == .connected else { return }
        let id = device.id + (app.map { "#" + $0 } ?? "") + (wireless ? "#wifi" : "")
        if let existing = android[id]?.window ?? ios[id]?.window {
            existing.effects.restoreInteraction()
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let scanner = DeviceScanner(overrides: model.overrides)
        switch device.platform {
        case .android:
            let controller = AndroidMirrorWindow()
            android[id] = controller
            controller.onClose = { [weak self] in self?.android[id] = nil }
            controller.show(device: device, scanner: scanner, app: app)
        case .ios:
            let controller = IOSMirrorWindow()
            ios[id] = controller
            controller.onClose = { [weak self] pending in
                guard let self else { return }
                self.ios[id] = nil
                guard let pending else { return }
                let token = UUID()
                self.closing[id] = (token, pending)
                Task { [weak self] in
                    await pending.value
                    if self?.closing[id]?.0 == token { self?.closing[id] = nil }
                }
            }
            controller.show(device: device, scanner: scanner, pendingRelease: closing[id]?.1, wireless: wireless)
        }
        if let window = android[id]?.window ?? ios[id]?.window {
            if android.count + ios.count == 1 { cascade = NSPoint(x: window.frame.minX, y: window.frame.maxY) }
            cascade = window.cascadeTopLeft(from: cascade)
        }
    }

    func restoreWindows() {
        for window in android.values.compactMap(\.window) + ios.values.compactMap(\.window) {
            window.effects.reset()
            if !window.effects.suspended {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.orderFront(nil)
            }
        }
    }

    func finishBeforeQuit() -> [Task<Void, Never>] {
        // Close listeners first so quitting never starts a new audio stream.
        for controller in android.values.sorted(by: { !$0.forwardingAudio && $1.forwardingAudio }) {
            controller.stop()
        }
        let tasks = ios.values.sorted { !$0.canPauseMedia && $1.canPauseMedia }
            .compactMap { $0.finishBeforeQuit() }
        return tasks + closing.values.map { $0.1 } + MirrorMedia.finishBeforeQuit()
    }
}

struct NativePhonePicker: View {
    let open: (Device) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var sources = [Device]()
    @State private var message: String?
    @State private var retry = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("iPhone · USB 直连").font(.title2.bold())
            Text("无需安装命令行工具。请用数据线连接、解锁并信任这台 Mac。仅列出系统提供的手机屏幕来源。").foregroundStyle(.secondary)
            if let message { Text(message).textSelection(.enabled) }
            else if sources.isEmpty { ProgressView("正在查找 iPhone…") }
            else {
                ScrollView {
                    ForEach(sources) { source in
                        HStack {
                            Text(source.name)
                            Text("…" + source.serial.suffix(8)).font(.caption.monospaced())
                            Spacer()
                            Button("投屏") { dismiss(); open(source) }
                        }
                    }
                }.frame(maxHeight: 180)
            }
            HStack {
                Button("重新查找") { retry += 1 }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(20).frame(width: 440)
        .task(id: retry) {
            message = nil
            sources = []
            do {
                let phones = try await IOSMirrorSession.localSources()
                try Task.checkCancellation()
                sources = phones
                if phones.isEmpty { message = "未找到 iPhone 屏幕。请检查连接，关闭其他投屏应用再试。" }
            } catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }
}

struct MirrorTextInput: View {
    let limit: Int
    let send: (String) -> Bool
    @State private var text = ""
    @State private var presented = false
    @State private var failed = false

    var body: some View {
        Button { presented = true } label: { Image(systemName: "keyboard") }
            .help("向手机当前输入框发送文本")
            .popover(isPresented: $presented) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(limit == 4096 ? "粘贴到 Android（会覆盖手机剪贴板）" : "通过 WDA 输入到 iPhone").font(.headline)
                    TextEditor(text: $text).frame(width: 310, height: 88)
                    if failed { Text("未能提交，请检查控制通道和文本后重试。").foregroundStyle(.red) }
                    HStack {
                        Text("\(text.utf8.count) / \(limit) 字节").font(.caption)
                        Spacer()
                        Button("发送") {
                            if send(text) { presented = false } else { failed = true }
                        }.disabled(text.isEmpty || text.utf8.count > limit).keyboardShortcut(.return, modifiers: .command)
                    }
                }.padding(14).onDisappear { text = ""; failed = false }
            }
    }
}
