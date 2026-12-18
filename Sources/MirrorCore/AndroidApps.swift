import Foundation

public struct AndroidAppPackage: Identifiable, Sendable, Equatable {
    public let id: String

    static func valid(_ name: String) -> Bool {
        name.utf8.count <= 255 && name.wholeMatch(of: #/^[A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)*$/#) != nil
    }

    static func focused(in line: String) -> String? {
        guard let match = line.firstMatch(of: #/mCurrentFocus=Window\{[^}\n]*?\s([a-zA-Z0-9_.]+)\//#) else { return nil }
        let package = String(match.1)
        return valid(package) ? package : nil
    }

    static func parse(_ output: String) -> [Self] {
        let packages = output.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            guard line.hasPrefix("package:") else { return nil }
            let id = String(line.dropFirst("package:".count))
            return valid(id) ? id : nil
        }
        return Set(packages).sorted().map { Self(id: $0) }
    }
}

public enum AndroidInstallError: LocalizedError {
    case resultUnconfirmed

    public var errorDescription: String? {
        "等待安装结果超时。请检查手机提示，再刷新应用列表确认，未自动重试。"
    }
}

extension DeviceScanner {
    public func androidApps(on device: Device, includeSystem: Bool = false) async throws -> [AndroidAppPackage] {
        let adb = try appsTool(for: device)
        var arguments = ["-s", device.adbSerial, "shell", "pm", "list", "packages"]
        if !includeSystem { arguments.append("-3") }
        let output = try Command.run(adb, arguments, timeout: 6).requireSuccess()
        try Task.checkCancellation()
        return AndroidAppPackage.parse(output.text)
    }

    public func installAndroidAPK(_ file: URL, on device: Device) async throws {
        let adb = try appsTool(for: device)
        guard file.isFileURL, file.pathExtension.lowercased() == "apk" else {
            throw CommandError.failed("请选择本机的单个 .apk 文件。")
        }
        let access = file.startAccessingSecurityScopedResource()
        defer { if access { file.stopAccessingSecurityScopedResource() } }
        let attributes = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard attributes.isRegularFile == true, let size = attributes.fileSize, (1...(512 << 20)).contains(size) else {
            throw CommandError.failed("APK 必须是非空普通文件，且不超过 512 MiB。")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard try handle.read(upToCount: 4) == Data([0x50, 0x4b, 0x03, 0x04]) else {
            throw CommandError.failed("所选文件不是有效的 APK 容器。")
        }
        try Task.checkCancellation()
        let result: CommandOutput
        do {
            result = try Command.run(adb, ["-s", device.adbSerial, "install", "-r", file.path], timeout: 120, maximumOutput: 65536)
        } catch CommandError.timeout {
            throw AndroidInstallError.resultUnconfirmed
        }
        // Incremental ADB installs can print an elapsed-time line after the success marker.
        let reportedSuccess = result.text.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces) == "Success"
        }
        guard result.status == 0, reportedSuccess else {
            let reason = (result.stderr + "\n" + result.text).split(whereSeparator: \.isNewline).last(where: { $0.contains("INSTALL_") || $0.contains("error:") })
            throw CommandError.failed(reason.map { String($0.prefix(280)) } ?? "设备没有确认安装成功。请检查手机上的安装提示。")
        }
    }

    func appsTool(for device: Device) throws -> String {
        guard device.platform == .android, device.connection == .connected else {
            throw CommandError.failed("请选择已连接并授权的 Android 设备")
        }
        return try tool("adb", override: overrides.adb)
    }
}
