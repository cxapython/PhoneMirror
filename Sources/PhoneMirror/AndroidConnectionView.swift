import AppKit
import CoreImage.CIFilterBuiltins
import MirrorCore
import SwiftUI

struct AndroidConnectionSheet: View {
    @ObservedObject var model: DeviceModel
    let device: Device?
    @Environment(\.dismiss) private var dismiss
    @State private var mode = 0
    @State private var address = ""
    @State private var code = ""
    @State private var qr = AndroidPairing()
    @State private var message = ""
    @State private var job: Task<Void, Never>?
    @State private var confirmTCP = false
    @State private var generation = 0
    @State private var available = false
    @State private var agreed = false
    private var scanner: DeviceScanner { DeviceScanner(overrides: model.overrides) }
    private var working: Bool { job != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("连接 Android", systemImage: "wifi").font(.title2.bold())
            if available {
                Picker("方式", selection: $mode) {
                    Text("扫码配对").tag(0); Text("六位配对码").tag(1); Text("连接").tag(2); Text("USB → Wi-Fi").tag(3)
                }.pickerStyle(.segmented).labelsHidden().disabled(working && mode != 0)
                GroupBox {
                    VStack(alignment: .leading, spacing: 14) {
                        switch mode {
                        case 0:
                            HStack(spacing: 18) {
                                if let image = qrImage {
                                    Image(nsImage: image).interpolation(.none).resizable().frame(width: 164, height: 164)
                                        .padding(20).background(.white, in: RoundedRectangle(cornerRadius: 8))
                                }
                                VStack(alignment: .leading, spacing: 12) {
                                    Text("Android 11 及以上").font(.headline)
                                    Text("1. 手机和 Mac 连接同一 Wi-Fi。\n2. 手机打开开发者选项 → 无线调试。\n3. 点「使用二维码配对设备」扫码。")
                                    Button("刷新二维码") { restartQR() }
                                }
                            }
                        case 1, 2:
                            Text(mode == 1 ? "手机打开「无线调试 → 使用配对码配对设备」，填写弹窗里的地址与六位码。" : "已配对的手机：填写「无线调试」主页的 IP 地址和端口，不要使用配对弹窗的端口。")
                            TextField("192.168.1.20:端口", text: $address)
                            if mode == 1 { SecureField("六位数字", text: $code) }
                            Button(mode == 1 ? "配对并连接" : "连接设备") {
                                let address = address, secret = code, pair = mode == 1
                                code = ""
                                run { scanner in
                                    if pair { return try await scanner.pairAndroid(address, code: secret) }
                                    return try await scanner.connectAndroid(address)
                                }
                            }.buttonStyle(.borderedProminent).disabled(working || address.isEmpty || (mode == 1 && code.count != 6))
                        default:
                            if let device, device.platform == .android, device.connection == .connected {
                                Text(device.name).font(.headline)
                                Text("保持 USB 连接，手机与 Mac 接入同一可信 Wi-Fi。切换会重启 ADB、断开投屏，并让手机在局域网监听 TCP 5555。")
                                HStack {
                                    Button("切换到 Wi-Fi") { confirmTCP = true }.disabled(!device.isUSBAndroid)
                                    Button("切回 USB") {
                                        run {
                                            let status = try await $0.restoreUSB(device)
                                            model.useWireless(false, for: device)
                                            return status
                                        }
                                    }
                                }.disabled(working)
                            } else { Text("请先在设备列表选中已授权的 Android 手机。") }
                        }
                    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: mode) { value in
                    cancel(); message = ""; address = ""; code = ""
                    if value == 0 { restartQR() }
                }
            } else {
                Text("未找到 ADB。可自动从 Google 下载并校验 Platform-Tools 37.0.0，仅安装到当前用户的 PhoneMirror 目录，不修改系统 PATH。")
                Link("查看 Android SDK 许可协议", destination: URL(string: "https://developer.android.com/studio/terms")!)
                Toggle("我已阅读并同意 Android SDK 许可协议", isOn: $agreed)
                Button("自动下载并安装 ADB") {
                    run { _ in
                        try await AndroidTools.install()
                        model.setTool(.adb, path: AndroidTools.adb.path)
                        available = true
                        mode = 2
                        return "ADB 已安装，可连接 USB 或选择无线配对。"
                    }
                }.disabled(!agreed || working).buttonStyle(.borderedProminent)
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction).disabled(working && (!available || mode != 0))
            }
        }.textFieldStyle(.roundedBorder).padding(22).frame(width: 570)
        .onAppear {
            available = (try? scanner.androidToolPath()) != nil
            if available { restartQR() }
        }
        .interactiveDismissDisabled(working && (!available || mode != 0))
        .onDisappear { cancel() }
        .alert("在当前网络启用 TCP 5555？", isPresented: $confirmTCP) {
            Button("取消", role: .cancel) {}
            Button("启用并连接") {
                if let device {
                    run {
                        let status = try await $0.usbToWiFi(device)
                        model.useWireless(true, for: device)
                        return status
                    }
                }
            }
        } message: { Text("仅在可信网络使用。完成后可在此切回 USB。") }
    }

    private var qrImage: NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(qr.payload.utf8)
        guard let output = filter.outputImage, let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cg, size: .zero)
    }

    private func cancel() { generation += 1; job?.cancel(); job = nil }
    private func restartQR() {
        let pairing = AndroidPairing()
        qr = pairing
        run { try await $0.waitForQR(pairing) }
    }
    private func run(_ action: @escaping @MainActor (DeviceScanner) async throws -> String) {
        cancel()
        let current = generation
        message = available && mode == 0 ? "等待手机扫码 · 90 秒" : "正在处理…"
        job = Task {
            do {
                let result = try await action(scanner)
                guard generation == current else { return }
                message = result
                model.refresh()
            } catch {
                guard generation == current else { return }
                message = error.localizedDescription
            }
            job = nil
        }
    }
}

struct SeenDevice: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let serial: String
    var date: Date
    var nickname: String
    var address: String?
}

struct DeviceHistorySheet: View {
    @ObservedObject var model: DeviceModel
    @Environment(\.dismiss) private var dismiss
    @State private var message = ""
    @State private var busy = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("历史设备").font(.title2.bold())
            Text("仅保存在这台 Mac · 最多 50 台。无线调试端口变化后，请重新连接。")
                .font(.callout).foregroundStyle(.secondary)
            List(model.history) { entry in
                let online = model.report?.devices.contains { $0.id == entry.id && $0.connection == .connected } == true
                HStack {
                    VStack(alignment: .leading) {
                        Text(entry.nickname.isEmpty ? entry.name : entry.nickname).bold()
                        Text("\(entry.name) · …\(entry.serial.suffix(6)) · \(entry.date.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if online { Text("已连接").foregroundStyle(.green) }
                    else if let address = entry.address {
                        Button("重连") {
                            busy = true
                            Task {
                                defer { busy = false }
                                do { message = try await DeviceScanner(overrides: model.overrides).connectAndroid(address); model.refresh() }
                                catch { message = error.localizedDescription }
                            }
                        }.disabled(busy).help(address)
                    }
                    Button("忘记") { model.forget(entry) }.disabled(online || busy)
                }.padding(.vertical, 4)
            }.overlay { if model.history.isEmpty { Text("还没有连接记录").foregroundStyle(.secondary) } }
            HStack { Text(message).font(.caption); Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.cancelAction) }
        }.padding(20).frame(width: 540, height: 420)
    }
}
