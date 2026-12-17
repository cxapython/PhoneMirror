import MirrorCore
import AppKit
import SwiftUI

struct AndroidHierarchySheet: View {
    let device: Device
    let scanner: DeviceScanner
    @Environment(\.dismiss) private var dismiss
    @State private var hierarchy: AndroidHierarchy?
    @State private var selection: AndroidNode.ID?
    @State private var query = ""
    @State private var loading = true
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("界面节点 · \(device.name)").font(.title2.bold()).lineLimit(1)
            Text("读取当前 Android 页面。节点只在这台 Mac 上显示。")
                .foregroundStyle(.secondary)
            Divider()
            if let hierarchy { inspector(hierarchy) }
            else if let error {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(error).textSelection(.enabled)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("正在读取界面节点…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            HStack {
                Button("重新读取") { attempt += 1 }.disabled(loading)
                if let hierarchy {
                    Text("读取于 \(hierarchy.capturedAt.formatted(date: .omitted, time: .standard))")
                        .foregroundStyle(.secondary).font(.caption)
                }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(minWidth: 720, idealWidth: 820, minHeight: 460, idealHeight: 550)
        .task(id: attempt) {
            hierarchy = nil
            error = nil
            selection = nil
            loading = true
            defer { if !Task.isCancelled { loading = false } }
            do {
                let result = try await scanner.inspectAndroidHierarchy(of: device)
                guard !Task.isCancelled else { return }
                hierarchy = result
                let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
                selection = result.nodes.first { term.isEmpty || $0.matches(term) }?.id
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func inspector(_ hierarchy: AndroidHierarchy) -> some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = term.isEmpty ? hierarchy.nodes : hierarchy.nodes.filter { $0.matches(term) }
        let node = selection.flatMap { id in visible.first { $0.id == id } }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("搜索文字、资源 ID、说明或类名", text: $query).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("搜索界面节点")
                Text("\(visible.count) / \(hierarchy.nodes.count) 个节点").monospacedDigit().foregroundStyle(.secondary)
            }
            HSplitView {
                List(visible, selection: $selection) { item in
                    Text(item.title).lineLimit(1)
                        .padding(.leading, term.isEmpty ? CGFloat(min(item.depth, 10)) * 10 : 0)
                        .tag(item.id)
                }
                .frame(minWidth: 300)
                .overlay {
                    if visible.isEmpty { Text("没有匹配的节点").foregroundStyle(.secondary) }
                }
                VStack(alignment: .leading, spacing: 8) {
                    if let node {
                        HStack {
                            Text("节点属性").font(.headline)
                            Spacer()
                            Button("复制属性") { copy(node) }
                        }
                        ScrollView {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(keys(node), id: \.self) { key in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(key).font(.caption).foregroundStyle(.secondary)
                                        Text(node.attributes[key] ?? "").textSelection(.enabled)
                                    }.frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    } else {
                        Text("选择节点查看属性").foregroundStyle(.secondary)
                    }
                }.padding(10).frame(minWidth: 280, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }.onChange(of: term) { _ in selection = node?.id ?? visible.first?.id }
    }

    private func keys(_ node: AndroidNode) -> [String] {
        let primary = ["text", "resource-id", "content-desc", "class", "package", "bounds"]
        return primary.filter { node.attributes[$0]?.isEmpty == false } + node.attributes.keys.sorted().filter { !primary.contains($0) && node.attributes[$0]?.isEmpty == false }
    }

    private func copy(_ node: AndroidNode) {
        let value = keys(node).map { "\($0): \(node.attributes[$0] ?? "")" }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}
