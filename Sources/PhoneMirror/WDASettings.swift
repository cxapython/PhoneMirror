import MirrorCore
import AppKit
import SwiftUI

struct WDASettings: View {
    let device: Device
    let scanner: DeviceScanner
    let connected: Bool
    let managed: Bool
    let connect: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var tools: WDASigning.Environment?
    @State private var team = ""
    @State private var automatic = false
    @State private var revision = 0

    private static func key(_ device: Device) -> String { "wda.signing.\(device.serial)" }
    static func signing(_ device: Device) -> WDASigning? {
        UserDefaults.standard.string(forKey: key(device)).flatMap(WDASigning.init)
    }
    static func record(_ date: Date?, for device: Device, signing: WDASigning) {
        UserDefaults.standard.set(date, forKey: "\(key(device)).\(signing.team).expiration")
    }

    private var selected: WDASigning? { WDASigning(team) }
    private var ready: Bool { tools?.iproxy != nil && (!automatic || (tools?.xcode != nil && selected != nil)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("iPhone 鼠标控制 · WDA").font(.title2.bold())
            Text("\(device.name) · …\(device.serial.suffix(8)) · \(connected ? (managed ? "本机启动" : "外部 WDA") : "未连接")")
                .foregroundStyle(.secondary)
            if let tools {
                HStack {
                    Text(tools.xcode?.lastPathComponent ?? "未找到完整 Xcode")
                    if let url = tools.xcode {
                        Button("打开 Xcode") { NSWorkspace.shared.open(url) }
                    }
                    Spacer()
                    Button("重新检测") { revision += 1 }
                }
                if let path = tools.iproxy {
                    Text("iproxy · \(path)").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("缺少 USB 转发工具。请在终端运行以下命令，或在设备工具中指定 iproxy 后重新打开投屏。")
                    Text("brew install libusbmuxd").font(.body.monospaced()).textSelection(.enabled)
                }
            } else { ProgressView("正在检测本机环境…") }
            Divider()
            Toggle("开启鼠标控制时，若 WDA 未运行，使用本机 Xcode 签名并启动", isOn: $automatic)
            if automatic {
                Text("请在 Xcode → Settings → Apple Accounts 登录自己的 Apple 账户，解锁并信任此 Mac，按需开启 iPhone 开发者模式。")
                HStack {
                    TextField("10 位 Team ID", text: $team).textFieldStyle(.roundedBorder)
                    if let teams = tools?.teams, !teams.isEmpty {
                        Menu("本机开发证书") {
                            ForEach(teams, id: \.self) { id in Button(id) { team = id } }
                        }.fixedSize()
                    }
                }
                if tools?.teams.isEmpty == true {
                    Text("没有检测到团队？在 Xcode 账户里选择团队，点 Manage Certificates → + → Apple Development，然后重新检测。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let teams = tools?.teams, !teams.isEmpty {
                    Text("团队列表来自本机证书，不代表 Xcode 已登录。请选择当前 Apple 账户所属的团队。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let selected {
                    Text("Bundle ID：\(selected.bundleID)").textSelection(.enabled)
                    if let date = UserDefaults.standard.object(forKey: "\(Self.key(device)).\(selected.team).expiration") as? Date {
                        Text("上次构建的描述文件\(date < Date() ? "已过期" : "有效至")：\(date.formatted())")
                    }
                } else if !team.isEmpty { Text("Team ID 需为 10 位英文字母或数字。").foregroundStyle(.orange) }
                Text("Xcode 可能向 Apple 注册这台设备和 App ID、更新签名并在手机上安装 WDA。仅在本机为此设备记住团队选择，不保存账户密码。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("仅连接手机上已经运行的 WDA，不进行安装。只读投屏无需配置此页。")
            }
            if connected { Text("更改将在下次开启鼠标控制时生效。").font(.caption) }
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("保存") { save(start: false) }.disabled(automatic && selected == nil)
                if !connected {
                    Button("保存并开启控制") { save(start: true) }.keyboardShortcut(.defaultAction).disabled(!ready)
                }
            }
        }
        .padding(22).frame(width: 496).fixedSize(horizontal: false, vertical: true)
        .onAppear {
            let saved = Self.signing(device)
            automatic = saved != nil
            team = saved?.team ?? ""
        }
        .task(id: revision) {
            let result = await WDASigning.inspect(scanner: scanner)
            guard !Task.isCancelled else { return }
            tools = result
            if team.isEmpty, result.teams.count == 1 { team = result.teams[0] }
        }
    }

    private func save(start: Bool) {
        UserDefaults.standard.set(automatic ? selected?.team : nil, forKey: Self.key(device))
        dismiss()
        if start { connect() }
    }
}
