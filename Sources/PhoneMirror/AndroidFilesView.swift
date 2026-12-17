import AppKit
import MirrorCore
import SwiftUI

struct AndroidFilesSheet: View {
    let device: Device
    let scanner: DeviceScanner
    @Environment(\.dismiss) private var dismiss
    @State private var folder = [String]()
    @State private var rows = [AndroidFile]()
    @State private var selected: String?
    @State private var name = ""
    @State private var editing = false
    @State private var creating = false
    @State private var deleting = false
    @State private var busy = false
    @State private var message = ""
    @State private var query = ""
    @State private var hovering = false
    private var visible: [AndroidFile] { rows.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) } }
    private var item: AndroidFile? { visible.first { $0.name == selected } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("文件管理 · \(device.name)", systemImage: "folder").font(.title2.bold())
            HStack {
                Button { folder.removeLast(); reload() } label: { Image(systemName: "chevron.left") }.disabled(folder.isEmpty)
                Button("共享存储") { folder = []; reload() }
                Button("下载") { folder = ["Download"]; reload() }
                Button { reload() } label: { Image(systemName: "arrow.clockwise") }
                Spacer()
                TextField("在当前目录搜索", text: $query).textFieldStyle(.roundedBorder).frame(width: 210)
            }
            Text((["/sdcard"] + folder).joined(separator: "/")).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            List(visible, selection: $selected) { entry in
                HStack {
                    Image(systemName: entry.directory ? "folder.fill" : "doc").foregroundStyle(entry.directory ? Color.accentColor : .secondary)
                    Text(entry.name).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if entry.directory { Image(systemName: "chevron.right").foregroundStyle(.secondary) }
                }.tag(entry.name).padding(.vertical, 3)
            }
            .contextMenu(forSelectionType: String.self) { _ in } primaryAction: { ids in
                if let entry = visible.first(where: { ids.contains($0.name) }) { open(entry) }
            }
            .overlay { if visible.isEmpty && !busy { Text("没有可显示的项目").foregroundStyle(.secondary) } }
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(hovering ? Color.accentColor : .clear, lineWidth: 2))
            .dropDestination(for: URL.self) { urls, _ in upload(urls) } isTargeted: { hovering = $0 }
            HStack {
                Button("上传…") {
                    let panel = NSOpenPanel(); panel.allowsMultipleSelection = true
                    if panel.runModal() == .OK { _ = upload(panel.urls) }
                }
                Button(item?.directory == true ? "打开" : "下载到 Mac…") { if let item { open(item) } }.disabled(item == nil)
                Button("新建文件夹") { name = ""; creating = true; editing = true }
                Button("重命名") { name = item?.name ?? ""; creating = false; editing = true }.disabled(item == nil)
                Button("删除", role: .destructive) { deleting = true }.disabled(item == nil)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Text(message.isEmpty ? "\(rows.count) 项 · 双击进入目录或下载，拖入文件只上传不安装。" : message)
                    .font(.callout).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
            }
        }.padding(20).frame(width: 690, height: 520).disabled(busy).interactiveDismissDisabled(busy)
        .onAppear { reload() }
        .alert(creating ? "新建文件夹" : "重命名", isPresented: $editing) {
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("确定") {
                let entry = item, make = creating, value = name
                perform {
                    if make { try await scanner.createFolder(value, in: folder, on: device) }
                    else if let entry { try await scanner.rename(entry, to: value, in: folder, on: device) }
                }
            }.disabled(name.isEmpty)
        }
        .alert("永久删除「\(item?.name ?? "")」？", isPresented: $deleting) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { if let item { perform { try await scanner.delete(item, in: folder, on: device) } } }
        } message: { Text("此操作不会移到废纸篓。只能删除文件或空目录。") }
    }

    private func open(_ entry: AndroidFile) {
        if entry.directory { folder.append(entry.name); reload(); return }
        let panel = NSSavePanel(); panel.nameFieldStringValue = entry.name
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform { try await scanner.download(folder + [entry.name], from: device, to: url) }
    }
    private func upload(_ urls: [URL]) -> Bool {
        guard !busy, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
        perform { for url in urls { try await scanner.upload(url, to: device, folder: folder) } }
        return true
    }
    private func reload() {
        rows = []; query = ""
        perform(loading: true) {}
    }
    private func perform(loading: Bool = false, _ action: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true; selected = nil; message = loading ? "读取中…" : "处理中…"
        Task {
            defer { busy = false }
            do { try await action(); message = loading ? "" : "操作完成" }
            catch { message = error.localizedDescription }
            do { rows = try await scanner.files(device, in: folder) }
            catch { rows = []; message = error.localizedDescription }
        }
    }
}

struct AndroidDrop: ViewModifier {
    let device: Device
    let scanner: DeviceScanner
    @State private var hovering = false
    @State private var pending = [URL]()
    @State private var confirming = false
    @State private var message = ""
    @State private var busy = false
    private var apk: Bool { pending.count == 1 && pending.first?.pathExtension.lowercased() == "apk" }

    func body(content: Content) -> some View {
        content.overlay {
            if hovering {
                RoundedRectangle(cornerRadius: 14).fill(.ultraThinMaterial).overlay {
                    Label("发送到 \(device.name) · APK 可选择安装", systemImage: "arrow.down.doc.fill").font(.title3.bold())
                }.padding(10).allowsHitTesting(false)
            }
        }.overlay(alignment: .bottom) {
            if !message.isEmpty {
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    Text(message).lineLimit(3)
                    if !busy { Button("关闭") { message = "" }.buttonStyle(.borderless) }
                }.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10)).padding()
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !busy, !confirming, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
            pending = urls; confirming = true; return true
        } isTargeted: { hovering = $0 }
        .alert("发送到 \(device.name)？", isPresented: $confirming) {
            Button("取消", role: .cancel) { pending = [] }
            Button("上传到 Download") { send(install: false) }
            if apk { Button("确认安装 APK") { send(install: true) } }
        } message: {
            Text(pending.prefix(3).map(\.lastPathComponent).joined(separator: "\n") + (apk ? "\n安装可能更新同签名的已有应用。" : "\n共 \(pending.count) 项 · 不覆盖同名文件。"))
        }
    }
    private func send(install: Bool) {
        let files = pending
        busy = true; pending = []
        Task {
            defer { busy = false }
            do {
                for (index, file) in files.enumerated() {
                    message = install ? "正在安装，请查看手机提示…" : "正在上传 \(index + 1)/\(files.count) · \(file.lastPathComponent)"
                    if install { try await scanner.installAndroidAPK(file, on: device) }
                    else { try await scanner.upload(file, to: device, folder: ["Download"]) }
                }
                message = install ? "设备已确认安装" : "已上传 \(files.count) 项到 Download"
            } catch { message = error.localizedDescription }
        }
    }
}
