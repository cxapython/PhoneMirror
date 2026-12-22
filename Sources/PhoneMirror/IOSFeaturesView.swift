import MirrorCore
import SwiftUI

struct IOSConnectionSheet: View {
    @ObservedObject var model: DeviceModel
    let open: (Device) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var message = ""
    @State private var target: Device?
    @State private var enabling = true
    @AppStorage("ios.wifi.phones") private var saved = Data()
    private var paired: [Device] { (try? JSONDecoder().decode([Device].self, from: saved)) ?? [] }
    @State private var localDevices = [Device]()
    private var wired: [Device] {
        let detected = model.devices.filter { $0.platform == .ios && $0.connection == .connected }
        return detected.isEmpty ? localDevices : detected
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("iPhone · Wi-Fi 投屏与控制", systemImage: "wifi").font(.title2.bold())
            Text("需要 iOS 27 开发者服务。首次用 USB 连接、解锁并信任 Mac，完成配置后拔线。手机与 Mac 需接入同一可互访的 Wi-Fi。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            GroupBox("USB 配置") {
                VStack(alignment: .leading) {
                    if wired.isEmpty {
                        HStack {
                            Text("未检测到 USB iPhone，请连接后刷新。")
                            Button("查找直连设备") {
                                busy = true; message = "正在查找 USB 设备…"
                                Task {
                                    defer { busy = false }
                                    do {
                                        localDevices = try await IOSMirrorSession.localSources()
                                        message = localDevices.isEmpty ? "未发现直连设备，请检查 USB 连接。" : ""
                                    } catch { message = error.localizedDescription }
                                }
                            }
                        }
                    }
                    ForEach(wired) { device in
                        HStack {
                            Text(device.name); Text("…" + device.serial.suffix(6)).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("配置无线") { enabling = true; target = device }
                            Button("关闭无线调试") { enabling = false; target = device }
                        }
                    }
                }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("已配置的 iPhone").font(.headline)
            List(paired) { device in
                HStack {
                    Text(model.devices.first { $0.id == device.id }?.name ?? device.name)
                    Text("…" + device.serial.suffix(6)).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("忘记") { change(device, forget: true) }
                    Button("无线投屏") { dismiss(); open(device) }.buttonStyle(.borderedProminent)
                }.padding(.vertical, 5)
            }.overlay { if paired.isEmpty { Text("暂无无线配对").foregroundStyle(.secondary) } }
            Text("忘记只移除本机配对记录，不会关闭手机的无线调试。无线投屏可独立开关键盘输入和手机声音，鼠标控制默认关闭。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Text(message).font(.callout).textSelection(.enabled)
                Spacer(); Button("刷新") { localDevices = []; model.refresh() }
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(20).frame(width: 568, height: 450).disabled(busy).interactiveDismissDisabled(busy)
        .alert(enabling ? "配置无线投屏？" : "关闭手机的无线调试？", isPresented: Binding(get: { target != nil }, set: { if !$0 { target = nil } }), presenting: target) { phone in
            Button("取消", role: .cancel) {}
            Button(enabling ? "配对并启用" : "关闭无线调试") { change(phone, enabled: enabling) }
        } message: { phone in
            Text(enabling ? "使用已信任的 USB 为「\(phone.name)」配对，启用无线调试并将配对记录存入这台 Mac 的钥匙串。" : "将影响其他使用「\(phone.name)」无线调试的开发工具。")
        }
    }
    private func change(_ device: Device, enabled: Bool = false, forget: Bool = false) {
        busy = true; message = "处理中…"
        Task {
            defer { busy = false }
            do {
                var phones = paired.filter { $0.id != device.id }
                if forget { try await IOSWireless.forget(device); message = "已移除本机配对。" }
                else {
                    try await IOSWireless.configure(device, enabled: enabled)
                    if !enabled { message = "已关闭无线调试。"; return }
                    phones.insert(device, at: 0); message = "USB 配置完成，请拔线后选择无线投屏。"
                }
                saved = try JSONEncoder().encode(phones)
            } catch { message = error.localizedDescription }
        }
    }
}

struct IOSShareDrop: ViewModifier {
    let device: Device
    let scanner: DeviceScanner
    let wireless: Bool
    @State private var urls = [URL]()
    @State private var visible = false
    @State private var hovering = false
    func body(content: Content) -> some View {
        if wireless { content } else { usbDrop(content) }
    }
    private func usbDrop(_ content: Content) -> some View {
        content.overlay {
            if hovering {
                Label("发送到 iPhone 应用共享目录", systemImage: "folder.badge.plus")
                    .font(.headline).padding(22).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)).allowsHitTesting(false)
            }
        }.dropDestination(for: URL.self) { files, _ in
            guard !visible, !files.isEmpty, files.allSatisfy(\.isFileURL) else { return false }
            urls = files; visible = true; return true
        } isTargeted: { hovering = $0 }
        .sheet(isPresented: $visible, onDismiss: { urls = [] }) {
            IOSShareSheet(device: device, scanner: scanner, urls: urls)
        }
    }
}

struct IOSShareSheet: View {
    let device: Device
    let scanner: DeviceScanner
    let urls: [URL]
    @Environment(\.dismiss) private var dismiss
    @State private var apps = [IOSAppPackage]()
    @State private var selection: String?
    @State private var busy = false
    @State private var message = "正在查找支持文件共享的应用…"
    @State private var finished = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("发送到 \(device.name)", systemImage: "folder").font(.title2.bold())
            Text(urls.prefix(3).map(\.lastPathComponent).joined(separator: "、") + " · 共 \(urls.count) 项").lineLimit(2)
            Text("通过 USB 写入所选应用的 Documents 目录，不覆盖同名文件。")
            List(apps, selection: $selection) { app in
                HStack { Text(app.name); Spacer(); Text(app.id).font(.caption).foregroundStyle(.secondary) }.tag(app.id)
            }.disabled(busy || finished)
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Text(message).font(.caption).textSelection(.enabled); Spacer()
                Button("关闭") { dismiss() }.disabled(busy).keyboardShortcut(.cancelAction)
                Button("确认发送") { send() }.disabled(busy || finished || selection == nil).buttonStyle(.borderedProminent)
            }
        }.padding(20).frame(width: 520, height: 410).interactiveDismissDisabled(busy)
        .task {
            do {
                guard !urls.contains(where: { $0.pathExtension.lowercased() == "ipa" }) else { message = "IPA 请从应用管理导入 LiveContainer。"; return }
                apps = try await scanner.sharingApps(device)
                message = apps.isEmpty ? "没有可接收文件的应用。" : "请选择目标应用。"
            } catch { message = error.localizedDescription }
        }
    }
    private func send() {
        guard let app = apps.first(where: { $0.id == selection }) else { return }
        busy = true
        Task {
            defer { busy = false }
            var count = 0
            do {
                for url in urls {
                    message = "正在发送 \(count + 1)/\(urls.count)"
                    try await scanner.share(url, with: app, on: device); count += 1
                }
                message = "已发送 \(count) 项到 \(app.name)"; finished = true
            } catch { message = "已发送 \(count) 项。\(error.localizedDescription)"; finished = count > 0 }
        }
    }
}

struct IOSVideoSheet: View {
    let wireless: Bool
    @State var settings: IOSVideoSettings
    let apply: (IOSVideoSettings) -> Void
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("iPhone 画质", systemImage: "slider.horizontal.3").font(.title2.bold())
            Form {
                Picker("画面长边上限", selection: $settings.longEdge) {
                    Text("原始尺寸").tag(0)
                    ForEach([720, 960, 1080, 1280, 1440, 1920, 2560], id: \.self) { Text("\($0) px") }
                }
                Picker("显示帧率上限", selection: $settings.fps) {
                    Text("跟随设备").tag(0)
                    ForEach([15, 24, 30, 45, 60], id: \.self) { Text("\($0) FPS") }
                }
                Stepper(settings.mbps == 0 ? "码率 · 自动" : "码率 · \(settings.mbps) Mbps", value: $settings.mbps, in: 0...80)
            }
            Text("长边和帧率由 Mac 调整。码率用于录屏，并向 CoreDevice 请求相应传输码率，设备可能忽略请求。\(wireless ? "" : "USB 设置非零码率时将改用 CoreDevice，需要免签 HID 开发服务，仅支持播放声音，不支持录音或 WDA。")")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("按设备保存。应用时将重新连接，需重新开启控制。").font(.caption)
            HStack {
                Button("恢复默认") { settings = IOSVideoSettings() }; Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存并应用") { apply(settings); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(22).frame(width: 438)
    }
}
