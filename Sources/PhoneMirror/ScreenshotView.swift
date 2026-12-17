import AppKit
import MirrorCore
import SwiftUI
import UniformTypeIdentifiers

struct ScreenshotSheet: View {
    let device: Device
    let scanner: DeviceScanner
    @Environment(\.dismiss) private var dismiss
    @State private var bytes: Data?
    @State private var error: String?
    @State private var savingError: String?
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("本机截图 · \(device.name)").font(.title2.bold()).lineLimit(1)
            Text("截图只留在这台 Mac。")
                .foregroundStyle(.secondary)
            Divider()
            Group {
                if let bytes, let preview = NSImage(data: bytes) {
                    Image(nsImage: preview).resizable().scaledToFit().accessibilityLabel("手机截图")
                } else if let error {
                    VStack(spacing: 9) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text(error).multilineTextAlignment(.center).textSelection(.enabled)
                        if device.platform == .ios {
                            Text("iPhone 截图需要设备信任和可用的开发者截图服务。")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.padding(16)
                } else {
                    ProgressView("正在截图…")
                }
            }
            .frame(width: 500, height: 410)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            if let savingError { Text(savingError).foregroundStyle(.red).font(.callout) }
            HStack {
                Button("重新截图") { attempt += 1 }.disabled(bytes == nil && error == nil)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存 PNG…") { save() }.disabled(bytes == nil).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .task(id: attempt) {
            bytes = nil
            error = nil
            savingError = nil
            do {
                let data = try await scanner.captureScreenshot(of: device)
                if !Task.isCancelled { bytes = data }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func save() {
        guard let bytes else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "PhoneMirror 截图.png"
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            do { try bytes.write(to: destination, options: .atomic) }
            catch { savingError = error.localizedDescription }
        }
    }
}
