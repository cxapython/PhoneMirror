import MirrorCore
import AppKit
import SwiftUI

struct AirPlaySheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var receiver = AirPlayReceiver.shared
    @State private var settingsFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label("iPhone 无线投屏", systemImage: "airplayvideo").font(.title2.bold())
            Text("让 iPhone 和 Mac 接入同一 Wi-Fi。在 iPhone 控制中心轻点「屏幕镜像」，选择下方接收器并按提示确认。")
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("系统接收器 · \(receiver.computerName)").bold().textSelection(.enabled)
                        Spacer()
                        Button("打开系统设置…") {
                            settingsFailed = !NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.AirDrop-Handoff-Settings.extension")!)
                        }
                    }
                    if receiver.discoveryFailed {
                        Text("无法检查本机广播，请在系统设置确认接收器状态。")
                    } else {
                        let names = receiver.services.filter { $0 != receiver.windowName }.sorted()
                        Text(names.isEmpty ? "未检测到其他本机广播；部分系统接收器仅对指定用户可见。" : "本机正在广播：" + names.joined(separator: "、"))
                    }
                    Text("系统设置 → 通用 → 隔空投送与接力（或连续互通）→ 隔空播放接收器。画面由 macOS 显示，关闭此面板不影响系统接收。")
                        .font(.callout).foregroundStyle(.secondary)
                    if settingsFailed { Text("未能跳转，请手动打开系统设置。").foregroundStyle(.orange) }
                }.padding(6)
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("独立窗口 · UxPlay").bold()
                        Spacer()
                        if receiver.windowName != nil {
                            Button("停止接收") { receiver.stopWindow() }
                        } else {
                            Button(receiver.starting ? "正在检查…" : "启动接收") { Task { await receiver.startWindow() } }
                                .disabled(receiver.uxplay == nil || receiver.starting)
                        }
                    }
                    if let name = receiver.windowName, let code = receiver.code {
                        Text("\(name)   ·   配对码 \(code)").font(.title3.monospacedDigit()).textSelection(.enabled)
                        Text(receiver.services.contains(name) ? "本机正在广播，等待手机选择。" : "进程已启动，尚未检测到广播。")
                    } else if receiver.uxplay == nil {
                        Text("未找到 UxPlay。系统接收器可直接使用；需要独立窗口时请另行安装 UxPlay 和 GStreamer。")
                    }
                    Text("仅在启动后向局域网提供接收服务。由 UxPlay 显示和播放，关闭面板即停止该窗口。")
                        .font(.callout).foregroundStyle(.secondary)
                    if let error = receiver.error { Text(error).foregroundStyle(.orange) }
                }.padding(6)
            }
            HStack {
                Text("AirPlay 只看画面和声音。录制、OCR 和鼠标控制请用 USB。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(receiver.windowName == nil ? "完成" : "停止并关闭") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 550).fixedSize(horizontal: false, vertical: true)
        .onAppear { receiver.observe() }
        .onDisappear { receiver.stopObserving(); receiver.stopWindow() }
    }
}
