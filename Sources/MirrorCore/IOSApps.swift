import Foundation

public struct IOSAppPackage: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let version: String?
    public let build: String?

    static func parse(_ data: Data) throws -> [Self] {
        guard let entries = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]] else {
            throw CommandError.failed("ideviceinstaller 没有返回有效的应用列表。")
        }
        func string(_ value: Any?) -> String? {
            guard let value = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return nil }
            return String(value.prefix(255))
        }
        var apps: [String: Self] = [:]
        for app in entries {
            guard let id = app["CFBundleIdentifier"] as? String,
                  id.utf8.count <= 255, id.wholeMatch(of: #/^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*$/#) != nil else { continue }
            let name = string(app["CFBundleDisplayName"]) ?? string(app["CFBundleName"]) ?? id
            apps[id] = Self(id: id, name: name, version: string(app["CFBundleShortVersionString"]),
                            build: string(app["CFBundleVersion"]))
        }
        return apps.values.sorted { a, b in
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.id < b.id : order == .orderedAscending
        }
    }
}

extension DeviceScanner {
    public func iosApps(on device: Device, includeSystem: Bool = false) async throws -> [IOSAppPackage] {
        try Self.requireIOSDevice(device)
        let installer = try tool("ideviceinstaller", override: overrides.ideviceInstaller)
        let attributes = ["CFBundleIdentifier", "CFBundleDisplayName", "CFBundleName", "CFBundleShortVersionString", "CFBundleVersion"]
        let arguments = ["-u", device.serial, "list", includeSystem ? "--all" : "--user", "--xml"] + attributes.flatMap { ["-a", $0] }
        let result = try Command.run(installer, arguments, timeout: 8, maximumOutput: 4 << 20).requireSuccess()
        try Task.checkCancellation()
        return try IOSAppPackage.parse(result.stdout)
    }

    /// A successful return means LiveContainer was opened for import, not that the IPA has been installed.
    public func openLiveContainerImport(_ file: URL, on device: Device) async throws {
        try Self.requireIOSDevice(device)
        guard file.isFileURL, file.pathExtension.lowercased() == "ipa" else {
            throw CommandError.failed("请选择本机的单个 .ipa 文件。")
        }
        let access = file.startAccessingSecurityScopedResource()
        defer { if access { file.stopAccessingSecurityScopedResource() } }
        let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attributes.isRegularFile == true, let size = attributes.fileSize, size > 0 else {
            throw CommandError.failed("IPA 必须是非空普通文件。")
        }
        let output: CommandOutput
        do {
            output = try Command.run("/bin/zsh", Self.liveContainerArguments(file, serial: device.serial),
                                     timeout: 960, maximumOutput: 1 << 20)
        } catch CommandError.timeout {
            throw CommandError.failed("等待 LiveContainer 导入超时。请查看手机上的提示，未自动重试。")
        }
        try Self.checkLiveContainerResult(output)
    }

    static func liveContainerArguments(_ file: URL, serial: String) -> [String] {
        ["-lic", "apps install \"$1\" --udid \"$2\"", "_", file.path, serial]
    }

    static func checkLiveContainerResult(_ output: CommandOutput) throws {
        if output.status != 0, output.stderr.contains("command not found: apps") {
            throw CommandError.failed("未找到 apps 函数。请先在本机 ~/.zshrc 配置 LiveContainer 的 apps install。")
        }
        _ = try output.requireSuccess()
        guard output.text.contains("已打开 LiveContainer 的 IPA 安装流程") else {
            throw CommandError.failed("未能确认 LiveContainer 已打开导入流程，请查看手机状态；未自动重试。")
        }
    }

    static func requireIOSDevice(_ device: Device) throws {
        guard device.platform == .ios, device.connection == .connected,
              iosIdentifiers(device.serial) == [device.serial] else {
            throw CommandError.failed("请选择已连接并信任这台 Mac 的 iPhone。")
        }
    }
}
