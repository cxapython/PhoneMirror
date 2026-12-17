import MirrorCore
import SwiftUI

struct AndroidVideoSheet: View {
    let device: Device
    let scanner: DeviceScanner
    @State var profile: AndroidVideoSettings
    let apply: (AndroidVideoSettings) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var available = [AndroidEncoder]()
    @State private var message = "正在检测设备编码器…"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("画质与编码 · \(device.name)", systemImage: "slider.horizontal.3").font(.title2.bold())
            GroupBox("视频参数") {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("自定义参数", isOn: $profile.custom)
                    if profile.custom {
                        slider("最长边", value: $profile.maxSize, limits: 320...3840, step: 16, unit: "px")
                        slider("帧率上限", value: $profile.fps, limits: 1...120, step: 1, unit: "FPS")
                        slider("码率", value: $profile.mbps, limits: 1...80, step: 1, unit: "Mbps")
                    } else {
                        Picker("预设", selection: $profile.quality) {
                            ForEach(MirrorQuality.allCases, id: \.self) { Text($0.rawValue) }
                        }.pickerStyle(.segmented)
                    }
                }.padding(10)
            }
            GroupBox("编码器") {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("编码", selection: Binding(get: { profile.codec }, set: { profile.codec = $0; profile.encoder = nil })) {
                        ForEach(MirrorVideoCodec.allCases, id: \.self) { Text($0.label) }
                    }.pickerStyle(.segmented)
                    Picker("实现", selection: $profile.encoder) {
                        Text("系统默认").tag(String?.none)
                        if let name = profile.encoder, !available.contains(where: { $0.name == name }) { Text(name).tag(Optional(name)) }
                        ForEach(available.filter { $0.codec == profile.codec }) { item in
                            Text("\(item.hardware ? "硬件" : "软件 / 其他") · \(item.name)").tag(Optional(item.name))
                        }
                    }
                    HStack {
                        Text(message).font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        if let best = available.first {
                            Button("使用推荐") { profile.codec = best.codec; profile.encoder = best.name }
                        }
                    }
                }.padding(10)
            }
            Text("按设备保存。应用后重新连接当前窗口，声音和控制会关闭。编码器启动失败会重试默认 H.264。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("恢复默认") { profile = AndroidVideoSettings() }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存并应用") { apply(profile); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 530).task {
            do {
                available = try await scanner.encoders(device)
                if let best = available.first { message = "检测到 \(available.count) 项，推荐 \(best.hardware ? "硬件" : "") \(best.codec.label)" }
            } catch { message = error.localizedDescription }
        }
    }

    private func slider(_ label: String, value: Binding<Int>, limits: ClosedRange<Int>, step: Int, unit: String) -> some View {
        HStack {
            Text(label).frame(width: 70, alignment: .leading)
            Slider(value: Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = min(limits.upperBound, Int($0)) }),
                   in: Double(limits.lowerBound)...Double(limits.upperBound), step: Double(step))
            Text("\(value.wrappedValue) \(unit)").monospacedDigit().frame(width: 90, alignment: .trailing)
        }
    }
}
