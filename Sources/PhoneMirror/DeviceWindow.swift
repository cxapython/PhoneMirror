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

private extension Device {
    var systemLabel: String { platform.rawValue + (systemVersion.map { " \($0)" } ?? "") }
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
    @State private var showPhoneOptions = false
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
            HSplitView {
                catalog.frame(minWidth: 244, idealWidth: 266, maxWidth: 320, maxHeight: .infinity)
                detail.frame(minWidth: 480, idealWidth: 670, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
                Button { showSettings = true } label: { Label("设置", systemImage: "gearshape") }
                    .help("登录时启动")
                Button { showTools = true } label: { Label("设备工具", systemImage: "wrench.and.screwdriver") }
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

    private func connectAndroid() {
        connectionDevice = selected
        showConnect = true
    }

    private var catalog: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("我的设备").font(.title3.bold())
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("搜索名称或序列号", text: $query).textFieldStyle(.plain)
                        .accessibilityLabel("搜索名称或序列号")
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("清空搜索")
                    }
                }
                .padding(.horizontal, 9).frame(height: 30)
                .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 8))
                Picker("设备平台", selection: $filter) {
                    ForEach(DeviceFilter.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            .padding(.horizontal, 16).padding(.top, 18).padding(.bottom, 10)

            if filteredDevices.isEmpty {
                VStack(spacing: 8) {
                    if model.report == nil && model.scanning {
                        ProgressView().controlSize(.small)
                        Text("正在扫描设备…")
                    } else {
                        Text(devices.isEmpty ? "未发现设备" : "没有符合条件的设备")
                        if !devices.isEmpty {
                            Button("清除筛选") { filter = .all; query = "" }.buttonStyle(.link)
                        }
                    }
                }
                .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(filteredDevices, selection: $selection) { device in
                    HStack(spacing: 12) {
                        DeviceArtwork(platform: device.platform, height: 36)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(device.name).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                            Text(device.systemLabel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        ConnectionLabel(connection: device.connection)
                            .font(.caption).foregroundStyle(.secondary).fixedSize()
                    }
                    .padding(.horizontal, 5).padding(.vertical, 5)
                    .contentShape(Rectangle()).help("\(device.name) · \(device.serial)")
                }
                .listStyle(.sidebar).scrollContentBackground(.hidden)
                .contextMenu(forSelectionType: Device.ID.self) { ids in
                    if let device = filteredDevices.first(where: { ids.contains($0.id) && $0.connection == .connected }) {
                        Button("本机投屏") { mirrors.show(device, using: model) }
                    }
                } primaryAction: { ids in
                    if let device = filteredDevices.first(where: { ids.contains($0.id) }) { mirrors.show(device, using: model) }
                }
                .accessibilityLabel("设备列表")
            }

            VStack(spacing: 2) {
                Divider().padding(.horizontal, 6).padding(.bottom, 7)
                Button { showPhoneOptions = true } label: { connectionRow("连接 iPhone", icon: "iphone.gen3") }
                    .popover(isPresented: $showPhoneOptions, arrowEdge: .trailing) {
                        VStack(spacing: 2) {
                            Button {
                                showPhoneOptions = false
                                showNativePhone = true
                            } label: { connectionRow("iPhone 直连…", icon: "cable.connector") }
                            Button {
                                showPhoneOptions = false
                                showPhoneWiFi = true
                            } label: { connectionRow("Wi-Fi 投屏与控制…", icon: "wifi") }
                        }.frame(width: 202).padding(6).buttonStyle(DeviceActionStyle())
                    }
                Button(action: connectAndroid) { connectionRow("连接 Android", icon: "smartphone") }
                    .help("ADB 安装、扫码、六位码和 USB 切换 Wi-Fi")
                Button { showAirPlay = true } label: { connectionRow("AirPlay", icon: "airplayvideo") }
                    .help("iPhone 无线投屏到这台 Mac")
            }
            .buttonStyle(DeviceActionStyle()).padding(.horizontal, 11).padding(.bottom, 10)
        }
    }

    private func connectionRow(_ title: String, icon: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary).frame(width: 20)
            Text(title).foregroundStyle(.primary)
            Spacer()
            Image(systemName: "chevron.right").font(.caption2.bold()).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 10).frame(height: 33).contentShape(Rectangle())
    }

    private var detail: some View {
        VStack(spacing: 0) {
            if !missingTools.isEmpty {
                HStack(spacing: 9) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(missingTools.map { "\($0.platform.rawValue)：\($0.failure ?? "")" }.joined(separator: "；"))
                        .font(.callout).lineLimit(2)
                    Spacer()
                    Button("查看工具") { showTools = true }.controlSize(.small)
                }
                .padding(.vertical, 9).padding(.horizontal, 14)
                .background(.orange.opacity(0.10))
            }
            if let device = selected {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        deviceHeader(device)
                        if let hint = device.hint {
                            Label(hint, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                        }
                        if device.connection == .connected { actions(device) }
                        information(device)
                    }
                    .frame(maxWidth: 740, alignment: .leading).padding(.horizontal, 28).padding(.vertical, 24).frame(maxWidth: .infinity)
                }.id(device.id)
            } else {
                welcome
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var welcome: some View {
        VStack(spacing: 12) {
            ConnectionArtwork().padding(.bottom, 8)
            if devices.isEmpty {
                Text("连接你的手机").font(.system(size: 22, weight: .semibold))
                Text("用数据线连接并解锁手机，或从侧栏选择无线连接。")
                    .foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    Button("iPhone 直连…") { showNativePhone = true }
                    Button("连接 Android…", action: connectAndroid)
                }.controlSize(.large).padding(.top, 8)
            } else if filteredDevices.isEmpty {
                Text("没有匹配的设备").font(.title2.bold())
                Text("试试更换平台，或搜索其他名称和序列号。").foregroundStyle(.secondary)
            } else {
                Text("选择一台设备").font(.title2.bold())
                Text("从侧栏选择设备查看详情，双击已连接的设备打开投屏。").foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center).padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func deviceHeader(_ device: Device) -> some View {
        HStack(spacing: 20) {
            DeviceArtwork(platform: device.platform, height: 96)
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    Text(device.name).font(.system(size: 22, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled).help(device.name)
                    if device.connection == .connected {
                        Button {
                            nickname = model.history.first { $0.id == device.id }?.nickname ?? ""
                            editingName = device
                        } label: { Image(systemName: "pencil") }.buttonStyle(.borderless).help("设置昵称").accessibilityLabel("设置昵称")
                    }
                }
                HStack(spacing: 8) {
                    ConnectionLabel(connection: device.connection)
                    Text("·")
                    if device.isWiFiAndroid { Label("Wi-Fi", systemImage: "wifi") }
                    else if device.isUSBAndroid { Label("USB", systemImage: "cable.connector") }
                    else { Text(device.systemLabel) }
                }.font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button { mirrors.show(device, using: model) } label: {
                HStack(spacing: 8) {
                    Label("开始投屏", systemImage: "display").fontWeight(.semibold)
                    Text("⌘↩").opacity(0.8)
                }.padding(.horizontal, 5)
            }
            .buttonStyle(.borderedProminent).controlSize(.large).fixedSize()
            .accessibilityLabel("开始投屏").keyboardShortcut(.return, modifiers: .command)
            .disabled(device.connection != .connected)
            .help(device.platform == .ios ? "原生 USB 投屏，可选 WDA 或实验性免签 HID 控制" : "在 Mac 上实时查看 Android 画面，可选手动控制")
        }
    }

    private func actions(_ device: Device) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 2) {
                action("截图", "camera") { screenshotDevice = device }
                    .help("本机截图 · 仅在这台 Mac 上查看和保存截图")
                action("应用管理", "square.grid.2x2") { appsDevice = device }
                    .help(device.platform == .ios ? "查看系统登记的应用，或向 LiveContainer 导入 IPA" : "应用启动器与安装 · 在手机启动、独立开窗或安装 APK")
                if device.platform == .ios {
                    action("无线投屏", "wifi") { showPhoneWiFi = true }.help("Wi-Fi 投屏与控制")
                } else {
                    action("文件管理", "folder") { filesDevice = device }
                    action("权限诊断", "stethoscope") {
                        Task {
                            do { diagnostic = try await DeviceScanner(overrides: model.overrides).androidDiagnostics(device) }
                            catch { diagnostic = error.localizedDescription }
                        }
                    }.help("控制权限诊断")
                    action("界面节点", "list.bullet.indent") { hierarchyDevice = device }
                        .help("在这台 Mac 上查看 Android 设备的当前界面节点")
                }
                action("设备日志", "doc.text.magnifyingglass") { logsDevice = device }
                    .help("查看\(device.platform.rawValue) 设备日志，不会上传")
            }.padding(.vertical, 8)
            Divider()
        }
    }

    private func action(_ title: String, _ icon: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            VStack(spacing: 7) {
                Image(systemName: icon).font(.system(size: 18, weight: .regular)).frame(height: 22)
                Text(title).font(.callout).lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 62).contentShape(Rectangle())
        }.buttonStyle(DeviceActionStyle())
    }

    private func information(_ device: Device) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("设备信息").font(.system(size: 14, weight: .semibold))
            VStack(spacing: 0) {
                if let model = device.model { field("型号", model); Divider() }
                field("系统", device.systemLabel)
                Divider()
                field(device.platform == .android ? "序列号" : "UDID", device.serial, copy: true)
                if let transport = device.androidTransport { Divider(); field("ADB 连接地址", transport) }
            }
            .padding(.horizontal, 14).padding(.vertical, 2)
            .background(.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func field(_ title: String, _ value: String, copy: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(.secondary).fixedSize()
            Spacer(minLength: 0)
            Text(value).font(copy ? .system(.callout, design: .monospaced) : .callout)
                .textSelection(.enabled).multilineTextAlignment(.trailing)
            if copy {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(value, forType: .string)
                } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless).help("复制设备标识").accessibilityLabel("复制设备标识")
            }
        }
        .font(.callout).padding(.vertical, 8)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text("\(devices.count) 台设备 · \(devices.filter { $0.connection == .connected }.count) 台已连接")
            Spacer()
            if model.scanning {
                ProgressView().controlSize(.mini)
                Text("刷新中…")
            } else if let timestamp = model.report?.timestamp {
                Text("上次刷新 \(timestamp.formatted(date: .omitted, time: .standard))").monospacedDigit()
            }
            Divider().frame(height: 12)
            Toggle("每 5 秒自动刷新", isOn: $autoRefresh).toggleStyle(.switch).controlSize(.small)
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 16).frame(height: 34)
    }
}

private struct DeviceActionStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(.primary.opacity(configuration.isPressed ? 0.12 : hovered ? 0.065 : 0), in: RoundedRectangle(cornerRadius: 7))
            .onHover { hovered = $0 }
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
