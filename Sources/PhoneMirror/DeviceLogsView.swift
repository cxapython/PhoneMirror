import MirrorCore
import AppKit
import SwiftUI

struct DeviceLogsSheet: View {
    let device: Device
    let scanner: DeviceScanner
    @Environment(\.dismiss) private var dismiss
    @State private var level: DeviceLogLevel = .info
    @State private var query = ""
    @State private var snapshot: DeviceLogSnapshot?
    @State private var error: String?
    @State private var loading = true
    @State private var attempt = 0

    private var visible: [String] {
        guard let snapshot else { return [] }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? snapshot.lines : snapshot.lines.filter { $0.localizedCaseInsensitiveContains(term) }
    }

    var body: some View {
        let lines = visible
        VStack(alignment: .leading, spacing: 12) {
            Text("\(device.platform.rawValue) 日志 · \(device.name)").font(.title2.bold()).lineLimit(1)
            Text(device.platform == .ios
                 ? "每次采样 3 秒，最多显示 \(DeviceLogSnapshot.lineLimit) 条；不读取历史归档。日志不会上传。"
                 : "每次读取最近 \(DeviceLogSnapshot.lineLimit) 条主缓冲区日志。日志只在本机显示。")
                .foregroundStyle(.secondary)
            HStack {
                Picker("级别", selection: $level) {
                    ForEach(DeviceLogLevel.allCases) { Text($0.title).tag($0) }
                }.fixedSize()
                TextField("搜索标签或日志内容", text: $query).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("搜索日志")
                if let snapshot {
                    Text("\(lines.count) / \(snapshot.lines.count) 条").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Divider()
            Group {
                if loading {
                    ProgressView("正在读取日志…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let error {
                    Text(error).textSelection(.enabled).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if lines.isEmpty {
                    Text(query.isEmpty ? "没有符合所选级别的日志" : "没有匹配的日志")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView([.horizontal, .vertical]) {
                        Text(lines.joined(separator: "\n"))
                            .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            .fixedSize(horizontal: true, vertical: true).padding(10)
                    }
                }
            }
            .frame(minHeight: 285, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Button("重新读取") { attempt += 1 }.disabled(loading)
                Button("复制可见日志") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
                }.disabled(lines.isEmpty || loading)
                if let snapshot {
                    Text("读取于 \(snapshot.capturedAt.formatted(date: .omitted, time: .standard))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(minWidth: 700, idealWidth: 820, minHeight: 460, idealHeight: 530)
        .task(id: Load(level: level, attempt: attempt)) {
            loading = true
            error = nil
            snapshot = nil
            defer { if !Task.isCancelled { loading = false } }
            do {
                let result: DeviceLogSnapshot
                switch device.platform {
                case .android: result = try await scanner.readAndroidLogs(of: device, level: level)
                case .ios: result = try await scanner.readIOSLogs(of: device, level: level)
                }
                if !Task.isCancelled { snapshot = result }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private struct Load: Equatable {
        let level: DeviceLogLevel
        let attempt: Int
    }
}
