import MirrorCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DeviceAppsSheet: View {
    let device: Device
    let scanner: DeviceScanner
    @Environment(\.dismiss) private var dismiss
    @State private var apps: [AppEntry] = []
    @State private var selected: String?
    @State private var query = ""
    @State private var system = false
    @State private var revision = 0
    @State private var loading = true
    @State private var installing = false
    @State private var choosing = false
    @State private var confirming = false
    @State private var pending: URL?
    @State private var listError: String?
    @State private var installError: String?
    @State private var success: String?

    private var isiOS: Bool { device.platform == .ios }
    private var packageExtension: String { isiOS ? "ipa" : "apk" }
    private var identifierLabel: String { isiOS ? "Bundle ID" : "包名" }

    private var visible: [AppEntry] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty ? apps : apps.filter {
            $0.id.localizedCaseInsensitiveContains(term) || $0.name?.localizedCaseInsensitiveContains(term) == true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("\(device.platform.rawValue) 应用管理 · \(device.name)").font(.title2.bold()).lineLimit(1)
            Text(isiOS ? "查看系统登记的应用；LiveContainer 容器内的应用请在手机上查看。"
                       : "查看手机已安装的包，或从这台 Mac 选择 APK 安装到当前设备。")
                .foregroundStyle(.secondary)
            HStack {
                TextField(isiOS ? "按应用名称或 Bundle ID 搜索" : "按包名搜索", text: $query)
                    .textFieldStyle(.roundedBorder).accessibilityLabel("搜索应用")
                Toggle("包含系统应用", isOn: $system).disabled(installing)
                Text("\(visible.count) / \(apps.count) 个应用").monospacedDigit().foregroundStyle(.secondary)
            }
            List(visible, selection: $selected) { app in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        if let name = app.name { Text(name).fontWeight(.medium).lineLimit(1) }
                        Text(app.id).font(.system(.callout, design: .monospaced))
                            .foregroundStyle(app.name == nil ? Color.primary : Color.secondary)
                    }
                    Spacer()
                    if let version = app.version { Text(version).foregroundStyle(.secondary) }
                }.tag(app.id)
            }.overlay {
                if loading { ProgressView("正在读取应用列表…") }
                else if let listError { Text(listError).textSelection(.enabled).padding(16) }
                else if visible.isEmpty { Text(query.isEmpty ? "没有可显示的应用" : "没有匹配的应用").foregroundStyle(.secondary) }
            }
            if installing { ProgressView(isiOS ? "正在上传并打开 LiveContainer…" : "正在安装，请查看手机是否需要确认…").controlSize(.small) }
            if let success {
                Label(success, systemImage: isiOS ? "info.circle" : "checkmark.circle")
                    .foregroundStyle(isiOS ? Color.secondary : Color.green)
            }
            if let installError { Text(installError).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Button("刷新列表") { revision += 1 }.disabled(installing || loading)
                Button("复制\(identifierLabel)") {
                    guard let selected, visible.contains(where: { $0.id == selected }) else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(selected, forType: .string)
                }.disabled(selected == nil)
                Spacer()
                Button(isiOS ? "导入 IPA 到 LC…" : "安装 APK…") { choosing = true }.disabled(installing)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(installing)
            }
        }
        .padding(20)
        .frame(minWidth: 640, idealWidth: 760, minHeight: 470, idealHeight: 540)
        .interactiveDismissDisabled(installing)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [UTType(filenameExtension: packageExtension) ?? .data]) { result in
            switch result {
            case .success(let file): pending = file; confirming = true
            case .failure(let error): installError = error.localizedDescription
            }
        }
        .alert(isiOS ? "导入到 \(device.name) 的 LiveContainer？" : "安装到 \(device.name)？", isPresented: $confirming, presenting: pending) { file in
            Button("取消", role: .cancel) { pending = nil }
            Button(isiOS ? "开始导入" : "确认安装") { pending = nil; install(file) }
        } message: { file in
            let detail = isiOS ? "保持手机解锁。打开导入流程后，请在手机上完成安装或替换。"
                               : "如果包名相同且签名兼容，可能更新手机上现有的应用。"
            Text("\(file.lastPathComponent)\n设备：\(device.serial)\n\(detail)")
        }
        .onChange(of: query) { _ in
            if !visible.contains(where: { $0.id == selected }) { selected = nil }
        }
        .task(id: Load(system: system, revision: revision)) {
            loading = true
            listError = nil
            apps = []
            selected = nil
            defer { if !Task.isCancelled { loading = false } }
            do {
                let result: [AppEntry]
                if isiOS {
                    result = try await scanner.iosApps(on: device, includeSystem: system).map {
                        AppEntry(id: $0.id, name: $0.name == $0.id ? nil : $0.name,
                                 version: Self.formatVersion($0.version, build: $0.build))
                    }
                } else {
                    result = try await scanner.androidApps(on: device, includeSystem: system).map {
                        AppEntry(id: $0.id, name: nil, version: nil)
                    }
                }
                if !Task.isCancelled { apps = result }
            } catch {
                if !Task.isCancelled { listError = error.localizedDescription }
            }
        }
    }

    private func install(_ file: URL) {
        guard !installing else { return }
        installing = true
        installError = nil
        success = nil
        Task {
            defer { installing = false }
            do {
                try await scanner.installAndroidAPK(file, on: device)
                success = "已安装 \(file.lastPathComponent)"
                revision += 1
            } catch {
                installError = error.localizedDescription
            }
        }
    }

    private static func formatVersion(_ version: String?, build: String?) -> String? {
        if let version, let build, build != version { return "\(version) (\(build))" }
        return version ?? build
    }

    private struct AppEntry: Identifiable {
        let id: String
        let name: String?
        let version: String?
    }

    private struct Load: Equatable {
        let system: Bool
        let revision: Int
    }
}
