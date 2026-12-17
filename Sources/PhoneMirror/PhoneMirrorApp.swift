import AppKit
import MirrorCore
import Combine
import ServiceManagement
import SwiftUI

@main
@MainActor
struct Launcher {
    static func main() async {
        if CommandLine.arguments.dropFirst() == ["--scan-once"] {
            let report = await DeviceScanner().scan()
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            do {
                let data = try encoder.encode(report)
                print(String(decoding: data, as: UTF8.self))
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
                exit(1)
            }
        } else {
            PhoneMirrorApp.main()
        }
    }
}

@MainActor
final class PhoneMirrorAppDelegate: NSObject, NSApplicationDelegate {
    let model = DeviceModel()
    let mirrors = LocalMirrors()
    private var refreshTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.refresh()
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                if UserDefaults.standard.object(forKey: "mirror.autoRefresh") as? Bool ?? true {
                    self.model.refresh()
                }
            }
        }
        refreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func requestQuit() {
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let group = DispatchGroup()
        var pending = mirrors.finishBeforeQuit()
        group.enter()
        let android = AndroidMirrorSession.finishBeforeQuit { group.leave() }
        if !android { group.leave() }
        if let receiver = AirPlayReceiver.shared.stopWindow() { pending.append(receiver) }
        for task in pending {
            group.enter()
            Task { await task.value; group.leave() }
        }
        guard android || !pending.isEmpty else { return .terminateNow }
        group.notify(queue: .main) { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
}

struct PhoneMirrorApp: App {
    @NSApplicationDelegateAdaptor(PhoneMirrorAppDelegate.self) private var appDelegate
    private var model: DeviceModel { appDelegate.model }

    var body: some Scene {
        Window("PhoneMirror · 本机投屏", id: "devices") {
            DeviceWindow(model: model, mirrors: appDelegate.mirrors)
                .frame(minWidth: 760, minHeight: 470)
        }
        .defaultSize(width: 900, height: 520)
        .commands {
            CommandGroup(replacing: .appTermination) {
                Button("退出 PhoneMirror") { appDelegate.requestQuit() }
                    .keyboardShortcut("q")
            }
            CommandMenu("设备") {
                Button("刷新设备") { model.refresh() }
                    .keyboardShortcut("r")
                    .disabled(model.scanning)
            }
        }
        Settings { MirrorSettings() }
        MenuBarExtra {
            MirrorStatusMenu(model: model, mirrors: appDelegate.mirrors, onQuit: appDelegate.requestQuit)
        } label: {
            Label("PhoneMirror", systemImage: "iphone.gen3")
        }
        .menuBarExtraStyle(.menu)
    }
}

@MainActor
private func bringMirrorToFront() {
    if #available(macOS 14, *) { NSApp.activate() }
    else { NSApp.activate(ignoringOtherApps: true) }
}

private struct MirrorStatusMenu: View {
    @ObservedObject var model: DeviceModel
    @Environment(\.openWindow) private var openWindow
    let mirrors: LocalMirrors
    let onQuit: () -> Void

    var body: some View {
        Text("仅本机投屏")
        ForEach(model.devices.filter { $0.connection == .connected }) { device in
            Button("投屏 · \(device.name) · \(device.serial.suffix(5))") {
                bringMirrorToFront()
                mirrors.show(device, using: model)
            }
        }
        Button("恢复所有投屏窗口") {
            bringMirrorToFront()
            mirrors.restoreWindows()
        }
        Button("打开设备管理") {
            openWindow(id: "devices")
            bringMirrorToFront()
        }
        Button("刷新设备") { model.refresh() }.disabled(model.scanning)
        Divider()
        Button("退出 PhoneMirror", action: onQuit)
    }
}

struct MirrorSettings: View {
    @State private var status = SMAppService.mainApp.status
    @State private var message = ""

    var body: some View {
        Form {
            Toggle("登录时启动", isOn: Binding(
                get: { status == .enabled || status == .requiresApproval },
                set: setStartAtLogin
            ))
            if status == .requiresApproval {
                Button("打开系统登录项设置") { SMAppService.openSystemSettingsLoginItems() }
            }
            Text("关闭设备窗口后，PhoneMirror 会继续在后台运行。可从菜单栏重新打开窗口。")
                .font(.caption).foregroundStyle(.secondary)
            if !message.isEmpty { Text(message).foregroundStyle(.red) }
        }
        .padding(20)
        .frame(width: 390)
        .onAppear { status = SMAppService.mainApp.status }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            status = SMAppService.mainApp.status
        }
    }

    private func setStartAtLogin(_ enabled: Bool) {
        message = ""
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch { message = error.localizedDescription }
        status = SMAppService.mainApp.status
    }
}

@MainActor
final class DeviceModel: ObservableObject {
    @Published private(set) var report: ScanReport?
    @Published private(set) var scanning = false
    @Published private(set) var overrides: ToolOverrides
    private var scanTask: Task<Void, Never>?
    private var revision = 0
    private var preferWireless = Set<String>()
    func useWireless(_ wireless: Bool, for device: Device) {
        if wireless { preferWireless.insert(device.serial) } else { preferWireless.remove(device.serial) }
        revision += 1
        refresh()
    }
    private let defaults: UserDefaults
    @Published private(set) var history: [SeenDevice] = []
    var devices: [Device] {
        (report?.devices ?? []).map { device in device.named(history.first { $0.id == device.id }?.nickname ?? "") }
    }

    func remember(_ report: ScanReport) {
        var updated = history
        for device in report.devices where device.connection == .connected {
            let previous = updated.first { $0.id == device.id }
            let address = device.androidTransport ?? device.serial
            let wifi = device.isWiFiAndroid && address.contains(":") ? address : previous?.address
            if let previous, previous.address == wifi, report.timestamp.timeIntervalSince(previous.date) < 60 { continue }
            updated.removeAll { $0.id == device.id }
            updated.insert(SeenDevice(id: device.id, name: device.name, serial: device.serial, date: report.timestamp,
                                      nickname: previous?.nickname ?? "", address: wifi), at: 0)
        }
        if updated != history { history = Array(updated.prefix(50)); saveHistory() }
    }
    private func saveHistory() { defaults.set(try? JSONEncoder().encode(history), forKey: "device.history") }
    func nickname(_ device: Device, _ text: String) {
        guard let index = history.firstIndex(where: { $0.id == device.id }) else { return }
        history[index].nickname = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48))
        saveHistory()
    }
    func forget(_ entry: SeenDevice) {
        history.removeAll { $0.id == entry.id }
        defaults.removeObject(forKey: "android.video." + entry.id)
        saveHistory()
    }

    enum Tool: String, CaseIterable, Identifiable {
        case adb, idevice_id, ideviceinfo, idevicescreenshot, idevicesyslog, ideviceinstaller, iproxy
        var id: Self { self }
        var keyPath: WritableKeyPath<ToolOverrides, String> {
            switch self {
            case .adb: return \.adb
            case .idevice_id: return \.ideviceID
            case .ideviceinfo: return \.ideviceInfo
            case .idevicescreenshot: return \.ideviceScreenshot
            case .idevicesyslog: return \.ideviceSyslog
            case .ideviceinstaller: return \.ideviceInstaller
            case .iproxy: return \.iproxy
            }
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var overrides = ToolOverrides()
        for tool in Tool.allCases {
            overrides[keyPath: tool.keyPath] = defaults.string(forKey: "tool.\(tool.rawValue)") ?? ""
        }
        self.overrides = overrides
        if let data = defaults.data(forKey: "device.history") { history = (try? JSONDecoder().decode([SeenDevice].self, from: data)) ?? [] }
    }

    func setTool(_ tool: Tool, path: String) {
        overrides[keyPath: tool.keyPath] = path
        defaults.set(path, forKey: "tool.\(tool.rawValue)")
        revision += 1
        refresh()
    }

    func refresh() {
        guard scanTask == nil else { return }
        scanning = true
        let scanner = DeviceScanner(overrides: overrides)
        let expected = revision
        scanTask = Task {
            let latest = await scanner.scan(preferWireless: preferWireless)
            scanTask = nil
            if expected == revision {
                remember(latest)
                report = latest
                scanning = false
            } else {
                refresh()
            }
        }
    }
}
