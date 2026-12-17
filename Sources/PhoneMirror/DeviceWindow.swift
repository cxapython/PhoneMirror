import MirrorCore
import AppKit
import SwiftUI

private enum DeviceFilter: String, CaseIterable, Identifiable {
    case all = "全部", android = "Android", ios = "iOS"
    var id: Self { self }

    func matches(_ device: Device) -> Bool {
        self == .all || rawValue == device.platform.rawValue
    }
}

struct DeviceWindow: View {
    @ObservedObject var model: DeviceModel
    @State private var filter: DeviceFilter = .all
    @State private var query = ""
    @State private var selection: Device.ID?
    @State private var showTools = false
    @State private var showConnect = false
    @State private var connectionDevice: Device?
    @State private var showHistory = false
    @State private var filesDevice: Device?
    @State private var diagnostic: String?
    @State private var editingName: Device?
    @State private var nickname = ""
    @AppStorage("android.firstADBPrompt") private var prompted = false
    @State private var showSettings = false
    @State private var screenshotDevice: Device?
    @State private var hierarchyDevice: Device?
    @State private var logsDevice: Device?
    @State private var showNativePhone = false
    @State private var showPhoneWiFi = false
    @State private var showAirPlay = false
    let mirrors: LocalMirrors
    @State private var appsDevice: Device?
    @AppStorage("mirror.autoRefresh") private var autoRefresh = true

    private var devices: [Device] { model.devices }
    private var filteredDevices: [Device] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return devices.filter { device in
            filter.matches(device) && (term.isEmpty || [device.name, device.serial, device.model ?? "", device.androidTransport ?? ""]
                .contains { $0.localizedCaseInsensitiveContains(term) })
        }
    }
    private var selected: Device? { filteredDevices.first(where: { $0.id == selection }) }
    private var missingTools: [ToolStatus] { model.report?.tools.filter { $0.failure != nil } ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HSplitView {
                catalog.frame(minWidth: 450, idealWidth: 540, maxWidth: .infinity, maxHeight: .infinity)
                detail.frame(minWidth: 260, idealWidth: 340, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            Divider()
            footer
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .toolbar {
            ToolbarItemGroup {
                Button { showHistory = true } label: { Label("历史设备", systemImage: "clock.arrow.circlepath") }.help("历史设备")
                Button { model.refresh() } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    .disabled(model.scanning)
                    .help("刷新设备（⌘R）")
                Button { showSettings = true } label: { Label("设置", systemImage: "slider.horizontal.3") }
                    .help("登录时启动")
                Button { showTools = true } label: { Label("设备工具", systemImage: "gearshape") }
                    .help("查看或指定设备工具路径")
            }
        }
        .sheet(isPresented: $showSettings) {
            VStack(alignment: .trailing, spacing: 0) {
                MirrorSettings()
                Button("完成") { showSettings = false }.keyboardShortcut(.defaultAction).padding([.bottom, .trailing], 16)
            }
        }
        .sheet(isPresented: $showConnect) { AndroidConnectionSheet(model: model, device: connectionDevice) }
        .sheet(isPresented: $showHistory) { DeviceHistorySheet(model: model) }
        .sheet(item: $filesDevice) { device in AndroidFilesSheet(device: device, scanner: DeviceScanner(overrides: model.overrides)) }
        .alert("设备昵称", isPresented: Binding(get: { editingName != nil }, set: { if !$0 { editingName = nil } }), presenting: editingName) { device in
            TextField("留空恢复原名", text: $nickname)
            Button("取消", role: .cancel) {}
            Button("保存") { model.nickname(device, nickname) }
        }
        .alert("控制权限诊断", isPresented: Binding(get: { diagnostic != nil }, set: { if !$0 { diagnostic = nil } })) {
            Button("完成") { diagnostic = nil }
        } message: { Text(diagnostic ?? "") }
        .sheet(isPresented: $showTools) { ToolsSheet(model: model) }
        .sheet(item: $screenshotDevice) { device in ScreenshotSheet(device: device, scanner: DeviceScanner(overrides: model.overrides)) }
        .sheet(item: $hierarchyDevice) { device in AndroidHierarchySheet(device: device, scanner: DeviceScanner(overrides: model.overrides)) }
        .sheet(item: $logsDevice) { device in DeviceLogsSheet(device: device, scanner: DeviceScanner(overrides: model.overrides)) }
        .sheet(item: $appsDevice) { device in DeviceAppsSheet(device: device, scanner: DeviceScanner(overrides: model.overrides)) { package in
            mirrors.show(device, using: model, app: package)
        } }
        .sheet(isPresented: $showAirPlay) { AirPlaySheet() }
        .sheet(isPresented: $showPhoneWiFi) {
            IOSConnectionSheet(model: model) { mirrors.show($0, using: model, wireless: true) }
        }
        .sheet(isPresented: $showNativePhone) {
            NativePhonePicker { mirrors.show($0, using: model) }
        }
        .task { selectAvailable(); model.refresh(); promptADB() }
        .onChange(of: model.report?.timestamp) { _ in promptADB() }
        .onChange(of: filteredDevices.map(\.id)) { _ in selectAvailable() }
    }

    private func promptADB() {
        guard !prompted, model.overrides.adb.isEmpty, model.report?.tools.contains(where: { $0.platform == .android && $0.paths.isEmpty }) == true else { return }
        prompted = true
        showConnect = true
    }

    private func selectAvailable() {
        if selected == nil {
            selection = (filteredDevices.first { $0.connection == .connected } ?? filteredDevices.first)?.id
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "iphone.radiowaves.left.and.right")
                .font(.system(size: 22, weight: .semibold))
                .frame(width: 46, height: 46)
                .foregroundStyle(Color.accentColor)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text("本机投屏").font(.title2.bold())
                Text("Android 与 iPhone · 双击设备打开").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button { connectionDevice = selected; showConnect = true } label: { Label("连接 Android", systemImage: "wifi") }
                .help("ADB 安装、扫码、六位码和 USB 切换 Wi-Fi")
            Button { showAirPlay = true } label: { Label("AirPlay", systemImage: "airplayvideo") }
                .help("iPhone 无线投屏到这台 Mac")
            Menu("连接 iPhone") {
                Button("iPhone 直连…") { showNativePhone = true }
                Button("Wi-Fi 投屏与控制…") { showPhoneWiFi = true }
            }.fixedSize()
            Button {
                if let selected { mirrors.show(selected, using: model) }
            } label: { Label("本机投屏", systemImage: "display") }
                .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
                .disabled(selected?.connection != .connected)
        }
        .padding(.horizontal, 20).padding(.vertical, 16)
    }

    private var catalog: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("设备平台", selection: $filter) {
                    ForEach(DeviceFilter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                TextField("搜索名称或序列号", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("搜索名称或序列号")
            }
            .padding(.horizontal, 14).padding(.vertical, 12)

            if !missingTools.isEmpty {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(missingTools.map { "\($0.platform.rawValue)：\($0.failure ?? "")" }.joined(separator: "；"))
                        .font(.caption).lineLimit(2)
                    Spacer()
                    Button("查看工具") { showTools = true }.controlSize(.small)
                }
                .padding(.vertical, 8).padding(.horizontal, 10)
                .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 14).padding(.bottom, 8)
            }

            if filteredDevices.isEmpty {
                VStack(spacing: 8) {
                    if model.report == nil && model.scanning {
                        ProgressView().controlSize(.small)
                        Text("正在扫描设备…")
                    } else {
                        Image(systemName: "cable.connector").font(.system(size: 28)).foregroundStyle(.secondary)
                        Text(devices.isEmpty ? "没有检测到设备" : "没有符合条件的设备").font(.headline)
                        Text(devices.isEmpty ? "连接并解锁手机，完成 USB 调试或信任授权后刷新。" : "试试更换平台或清空搜索条件。")
                            .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                }
                .padding(20).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(filteredDevices, selection: $selection) {
                    TableColumn("设备") { device in
                        Label(device.name, systemImage: "iphone")
                    }.width(min: 130, ideal: 200)
                    TableColumn("平台") { Text($0.platform.rawValue) }.width(min: 62, ideal: 74)
                    TableColumn("状态") { ConnectionLabel(connection: $0.connection) }.width(min: 80, ideal: 105)
                }
                .contextMenu(forSelectionType: Device.ID.self) { ids in
                    if let device = filteredDevices.first(where: { ids.contains($0.id) && $0.connection == .connected }) {
                        Button("本机投屏") { mirrors.show(device, using: model) }
                    }
                } primaryAction: { ids in
                    if let device = filteredDevices.first(where: { ids.contains($0.id) }) { mirrors.show(device, using: model) }
                }
                .accessibilityLabel("设备列表")
            }
        }
    }

    private var detail: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("设备详情").font(.headline)
                if let device = selected {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(device.name).font(.title2.bold()).textSelection(.enabled)
                            if device.connection == .connected {
                                Button {
                                    nickname = model.history.first { $0.id == device.id }?.nickname ?? ""
                                    editingName = device
                                } label: { Image(systemName: "pencil") }.buttonStyle(.borderless).help("设置昵称")
                            }
                        }
                        ConnectionLabel(connection: device.connection)
                    }
                    Divider()
                    field("平台", device.platform.rawValue)
                    if let model = device.model { field("型号", model) }
                    if let version = device.systemVersion { field("系统版本", version) }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(device.platform == .android ? "序列号" : "UDID")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(device.serial, forType: .string)
                            } label: { Image(systemName: "doc.on.doc") }
                                .buttonStyle(.borderless).help("复制设备标识").accessibilityLabel("复制设备标识")
                        }
                        Text(device.serial).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    }
                    if let transport = device.androidTransport { field("ADB 连接地址", transport) }
                    if device.connection == .connected {
                        Divider()
                        Button { screenshotDevice = device } label: { Label("本机截图", systemImage: "camera") }
                            .help("仅在这台 Mac 上查看和保存截图")
                        Button {
                            mirrors.show(device, using: model)
                        } label: { Label("本机实时投屏", systemImage: "display") }
                            .help(device.platform == .ios ? "原生 USB 投屏，可选 WDA 或实验性免签 HID 控制" : "在 Mac 上实时查看 Android 画面，可选手动控制")
                        if device.platform == .ios {
                            Button { showPhoneWiFi = true } label: { Label("Wi-Fi 投屏与控制", systemImage: "wifi") }
                        }
                        if device.platform == .android {
                            Button { filesDevice = device } label: { Label("文件管理", systemImage: "folder") }
                            Button {
                                Task {
                                    do { diagnostic = try await DeviceScanner(overrides: model.overrides).androidDiagnostics(device) }
                                    catch { diagnostic = error.localizedDescription }
                                }
                            } label: { Label("控制权限诊断", systemImage: "stethoscope") }
                            Button { hierarchyDevice = device } label: { Label("界面节点", systemImage: "list.bullet.indent") }
                                .help("在这台 Mac 上查看 Android 设备的当前界面节点")
                        }
                        Button { logsDevice = device } label: { Label("\(device.platform.rawValue) 日志", systemImage: "doc.text.magnifyingglass") }
                            .help("查看设备日志，不会上传")
                        Button { appsDevice = device } label: { Label(device.platform == .android ? "应用启动器与安装" : "应用管理", systemImage: "square.grid.2x2") }
                            .help(device.platform == .ios ? "查看系统登记的应用，或向 LiveContainer 导入 IPA" : "搜索应用，在手机启动、独立开窗或安装 APK")
                    }
                    if let hint = device.hint {
                        Text(hint).font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    Text("在列表中选择一台设备查看信息。").font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(19)
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func field(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout).textSelection(.enabled)
        }
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Text("\(devices.count) 台设备 · \(devices.filter { $0.connection == .connected }.count) 台已连接")
            if model.scanning {
                ProgressView().controlSize(.small)
                Text("刷新中…")
            } else if let timestamp = model.report?.timestamp {
                Text("上次刷新：\(timestamp.formatted(date: .omitted, time: .standard))")
            }
            Spacer()
            Toggle("每 5 秒自动刷新", isOn: $autoRefresh).toggleStyle(.switch).controlSize(.small)
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 16).padding(.vertical, 9)
    }
}

private struct ConnectionLabel: View {
    let connection: Connection
    private var color: Color {
        switch connection {
        case .connected: return .green
        case .authorizationRequired, .unavailable: return .orange
        case .offline: return .gray
        }
    }
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(connection.title)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ToolsSheet: View {
    @ObservedObject var model: DeviceModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("设备工具").font(.title2.bold())
            Text("Android 使用 SDK Platform-Tools 的 adb；iOS 使用 libimobiledevice（含截图和日志），应用列表使用 ideviceinstaller，iOS 鼠标控制使用 iproxy 转发 WDA。PhoneMirror 会在常见安装位置自动查找，也可以手动选择。")
                .foregroundStyle(.secondary)
            Divider()
            ForEach(DeviceModel.Tool.allCases) { tool in
                let picked = model.overrides[keyPath: tool.keyPath]
                let detected = model.report?.tools.flatMap(\.paths).first { URL(fileURLWithPath: $0).lastPathComponent == tool.rawValue }
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(tool.rawValue).font(.headline)
                        Text(picked.isEmpty ? (detected ?? "未找到") : picked)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                    Spacer()
                    if !picked.isEmpty { Button("恢复自动") { model.setTool(tool, path: "") } }
                    Button("选择…") { choose(tool) }
                }
            }
            if let failures = model.report?.tools.compactMap(\.failure), !failures.isEmpty {
                Text(failures.joined(separator: "\n")).foregroundStyle(.secondary).font(.caption).textSelection(.enabled)
            }
            Divider()
            HStack {
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 540)
    }

    private func choose(_ tool: DeviceModel.Tool) {
        let panel = NSOpenPanel()
        panel.title = "选择 \(tool.rawValue)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.begin { response in
            if response == .OK, let url = panel.url { model.setTool(tool, path: url.path) }
        }
    }
}
