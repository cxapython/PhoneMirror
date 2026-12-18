import MirrorCore
import SwiftUI
import UniformTypeIdentifiers

struct GameEditorBar: View {
    @ObservedObject var game: MirrorGameMode
    let start: () -> Void
    @State private var naming: Naming?
    @State private var confirmingDelete = false
    @State private var confirmingRestore = false
    @State private var adjusting = false
    @State private var fileError: String?

    enum Naming: String, Identifiable {
        case blank = "新建空白脚本", copy = "另存为新脚本", rename = "重命名脚本"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(spacing: 7) {
            if let capture = game.capture {
                HStack {
                    Text(capture.marker.map { "改绑「\($0.label)」" } ?? "添加按键").bold()
                    Text("按下键盘按键，或在画面内按鼠标键")
                    Spacer()
                    Button("取消 (Esc)") { game.cancelCapture() }
                }
                HStack {
                    if let message = game.message {
                        Text(message).foregroundStyle(.orange)
                    } else {
                        Text("支持鼠标左键、右键、中键和侧键。一次绑定一个键。")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let marker = capture.marker {
                        Button("删除按键", role: .destructive) { game.remove(marker.id) }
                    }
                }.font(.caption).frame(minHeight: 20)
            } else {
                HStack {
                    Picker("脚本", selection: Binding(get: { game.profile }, set: game.select)) {
                        ForEach(game.names, id: \.self) { name in
                            Text(name == MirrorGameMode.preset ? "\(name)（内置）" : name).tag(name)
                        }
                    }.frame(maxWidth: 206)
                    scripts
                    Spacer(minLength: 4)
                    visibility
                    Button("摇杆与视角") { adjusting = true }
                        .popover(isPresented: $adjusting) { controls }
                }
                HStack {
                    if let message = game.message {
                        Text(message).foregroundStyle(.orange).font(.caption)
                    } else {
                        Text("点空白处添加，点按键改绑，拖动定位，右键隐藏或删除。")
                            .foregroundStyle(.secondary).font(.caption)
                    }
                    Spacer(minLength: 4)
                    Button("保存并关闭") { game.exit() }
                    Button("开始游戏", action: start).buttonStyle(.borderedProminent)
                        .disabled(!game.layout.markers.contains(where: \.visible))
                        .help("锁定鼠标并开始游戏，按 Esc 释放")
                }
            }
        }
        .controlSize(.small).padding(.horizontal, 12).padding(.vertical, 9)
        .sheet(item: $naming) { action in
            GameNameSheet(game: game, action: action, name: action == .rename ? game.profile : "")
        }
        .alert("删除脚本「\(game.profile)」？", isPresented: $confirmingDelete) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { game.deleteProfile() }
        } message: { Text("删除后将切回《原神》。此操作无法撤销。") }
        .alert("恢复《原神》内置预设？", isPresented: $confirmingRestore) {
            Button("取消", role: .cancel) {}
            Button("恢复预设", role: .destructive) { game.restorePreset() }
        } message: { Text("将替换当前键位、摇杆和视角设置。要保留修改，请先另存为新脚本。") }
        .alert("脚本文件操作失败", isPresented: Binding(get: { fileError != nil }, set: { if !$0 { fileError = nil } })) {
            Button("好") {}
        } message: { Text(fileError ?? "") }
    }

    private var scripts: some View {
        Menu("管理脚本") {
            Button("新建空白脚本…") { naming = .blank }
            Button("另存为新脚本…") { naming = .copy }
            Button("重命名…") { naming = .rename }.disabled(game.profile == MirrorGameMode.preset)
            Divider()
            Button("导入 JSON…", action: importFile)
            Button("导出 JSON…", action: exportFile)
            Divider()
            if game.profile == MirrorGameMode.preset {
                Button("恢复《原神》预设…") { confirmingRestore = true }
            } else {
                Button("删除当前脚本…", role: .destructive) { confirmingDelete = true }
            }
        }.fixedSize()
    }

    private var visibility: some View {
        Menu {
            ForEach(game.layout.markers) { marker in
                Toggle(marker.isStick ? "WASD 摇杆" : marker.label,
                       isOn: Binding(get: { marker.visible }, set: { game.setVisible($0, id: marker.id) }))
            }
        } label: { Label("显示键位", systemImage: "eye") }
        .fixedSize().help("取消勾选可隐藏并停用键位，重新勾选恢复原位置。")
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("WASD 摇杆", isOn: enabled(.stick))
            HStack {
                Text("摇杆半径")
                Slider(value: $game.layout.stickRadius, in: 0.04...0.22)
                Text(String(format: "%.1f%%", game.layout.stickRadius * 100)).monospacedDigit()
            }.disabled(!game.layout.isVisible(.stick))
            Divider()
            Toggle("鼠标转动视角与滚轮缩放", isOn: enabled(.look))
            Toggle("滑动方向与鼠标一致", isOn: Binding(get: { game.layout.swipeFollowsMouse == true },
                                                     set: { game.layout.swipeFollowsMouse = $0 }))
                .disabled(!game.layout.isVisible(.look))
            HStack {
                Text("灵敏度")
                Slider(value: $game.layout.sensitivity, in: 0.25...3)
                Text(String(format: "%.2f×", game.layout.sensitivity)).monospacedDigit()
            }.disabled(!game.layout.isVisible(.look))
            if let message = game.message { Text(message).foregroundStyle(.orange).font(.caption) }
        }.padding().frame(width: 300).onDisappear { game.save() }
    }

    private func enabled(_ target: HIDGameLayout.Target) -> Binding<Bool> {
        Binding(get: { game.layout.isVisible(target) }, set: { game.setVisible($0, for: target) })
    }

    private func importFile() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.message = "导入按键脚本。同名脚本将自动添加编号，不会覆盖。"
        panel.beginSheetModal(for: window) { result in
            guard result == .OK, let url = panel.url, game.mode == .editing else { return }
            do { try game.importFile(at: url) }
            catch is DecodingError {
                fileError = "无法识别文件，请选择 PhoneMirror 导出的 JSON 按键脚本。"
            } catch { fileError = error.localizedDescription }
        }
    }

    private func exportFile() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = game.profile.replacingOccurrences(of: "/", with: "-") + ".json"
        panel.beginSheetModal(for: window) { result in
            guard result == .OK, let url = panel.url else { return }
            do { try game.exportScript().write(to: url, options: .atomic) }
            catch { fileError = error.localizedDescription }
        }
    }
}

private struct GameNameSheet: View {
    @ObservedObject var game: MirrorGameMode
    let action: GameEditorBar.Naming
    @State var name: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(action.rawValue).font(.headline)
            TextField("脚本名称", text: $name)
            if !name.isEmpty, name != game.profile || action != .rename, let error = game.nameError(name) {
                Text(error).font(.caption).foregroundStyle(.orange)
            } else if action == .blank {
                Text("从空白画面开始，可在「摇杆与视角」中启用对应功能。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    switch action {
                    case .blank: game.newBlank(as: name)
                    case .copy: game.duplicate(as: name)
                    case .rename: game.rename(to: name)
                    }
                    dismiss()
                }.disabled(game.nameError(name) != nil).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 350)
    }
}
