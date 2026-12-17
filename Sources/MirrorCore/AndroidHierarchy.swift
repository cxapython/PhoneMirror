import Foundation

public struct AndroidNode: Identifiable, Sendable {
    public let id: Int
    public let depth: Int
    public let parentID: Int?
    public let attributes: [String: String]

    public var title: String {
        for key in ["text", "content-desc", "resource-id", "class"] {
            if let value = attributes[key], !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return value }
        }
        return "节点 \(id + 1)"
    }

    public func matches(_ query: String) -> Bool {
        ["text", "content-desc", "resource-id", "class", "package"].contains {
            attributes[$0]?.localizedCaseInsensitiveContains(query) == true
        }
    }
}

public struct AndroidHierarchy: Sendable {
    public let nodes: [AndroidNode]
    public let capturedAt: Date

    static let maximumBytes = 2 << 20
    static let maximumNodes = 8_000
    static let maximumDepth = 128

    static func parse(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw CommandError.outputTooLarge }
        let invalid = CommandError.failed("未读取到有效的界面节点。请解锁手机，停在目标页面后重试。")
        guard let raw = String(data: data, encoding: .utf8),
              let end = raw.range(of: "</hierarchy>"),
              !raw[..<end.upperBound].contains("<!") else { throw invalid }
        // UIAutomator appends a human-readable dump confirmation after the XML on stdout.
        let reader = HierarchyReader()
        let parser = XMLParser(data: Data(raw[..<end.upperBound].utf8))
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        let success = parser.parse()
        if reader.exceededLimits { throw CommandError.outputTooLarge }
        guard success, reader.closedRoot, !reader.nodes.isEmpty else { throw invalid }
        return Self(nodes: reader.nodes, capturedAt: Date())
    }
}

private final class HierarchyReader: NSObject, XMLParserDelegate {
    private var openedRoot = false
    private var stack: [Int] = []
    private(set) var closedRoot = false
    private(set) var exceededLimits = false
    private(set) var nodes: [AndroidNode] = []

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes attrs: [String: String]) {
        if !openedRoot && name == "hierarchy" {
            openedRoot = true
            return
        }
        guard openedRoot, !closedRoot, name == "node" else { parser.abortParsing(); return }
        guard nodes.count < AndroidHierarchy.maximumNodes, stack.count < AndroidHierarchy.maximumDepth else {
            exceededLimits = true
            parser.abortParsing()
            return
        }
        var fields = attrs
        if fields["password"] == "true" {
            fields["text"] = "[密码字段]"
            fields.removeValue(forKey: "content-desc")
        }
        let id = nodes.count
        nodes.append(AndroidNode(id: id, depth: stack.count, parentID: stack.last, attributes: fields))
        stack.append(id)
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "node" { _ = stack.popLast() }
        if name == "hierarchy", stack.isEmpty { closedRoot = true }
    }
}

extension DeviceScanner {
    public func inspectAndroidHierarchy(of device: Device) async throws -> AndroidHierarchy {
        guard device.platform == .android, device.connection == .connected else {
            throw CommandError.failed("请选择已连接并授权的 Android 设备")
        }
        let adb = try tool("adb", override: overrides.adb)
        let output = try Command.run(adb, ["-s", device.adbSerial, "exec-out", "uiautomator", "dump", "/dev/tty"],
                                     timeout: 16, maximumOutput: AndroidHierarchy.maximumBytes).requireSuccess()
        try Task.checkCancellation()
        return try AndroidHierarchy.parse(output.stdout)
    }
}
