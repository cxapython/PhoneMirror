import Foundation

public struct AndroidFile: Sendable, Hashable, Identifiable {
    public let name: String
    public let directory: Bool
    public var id: String { name }

    // Every shell argument stays a single word, including spaces and apostrophes.
    static func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    static func path(_ parts: [String]) throws -> String {
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && $0.utf8.count <= 255 &&
            $0.rangeOfCharacter(from: .controlCharacters) == nil }) else { throw CommandError.failed("文件名无效或超出共享存储范围。") }
        return (["/sdcard"] + parts).joined(separator: "/")
    }
}

extension DeviceScanner {
    private func fileCommand(_ device: Device, _ command: String) throws -> CommandOutput {
        try Command.run(appsTool(for: device), ["-s", device.adbSerial, "shell", command], timeout: 12, maximumOutput: 4 << 20).requireSuccess()
    }

    public func files(_ device: Device, in folder: [String]) async throws -> [AndroidFile] {
        let path = AndroidFile.quote(try AndroidFile.path(folder))
        let output = try fileCommand(device, "cd \(path) && find . -mindepth 1 -maxdepth 1 -type d -print0 && printf '\\0' && find . -mindepth 1 -maxdepth 1 -type f -print0")
        var list = [AndroidFile](), directory = true
        for bytes in output.stdout.split(separator: 0, omittingEmptySubsequences: false) {
            if bytes.isEmpty { directory = false; continue }
            guard let path = String(data: bytes, encoding: .utf8), path.hasPrefix("./") else { continue }
            let name = String(path.dropFirst(2))
            if (try? AndroidFile.path([name])) != nil { list.append(AndroidFile(name: name, directory: directory)) }
        }
        return list.sorted { $0.directory != $1.directory ? $0.directory : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func unusedPath(_ device: Device, _ parts: [String]) throws -> String {
        let path = try AndroidFile.path(parts)
        let result = try fileCommand(device, "if [ -e \(AndroidFile.quote(path)) ] || [ -L \(AndroidFile.quote(path)) ]; then echo exists; fi")
        guard result.text.isEmpty else { throw CommandError.failed("手机已存在同名项目，请改名后重试。") }
        return path
    }

    public func upload(_ url: URL, to device: Device, folder: [String]) async throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CommandError.failed("请拖入普通文件。")
        }
        if folder == ["Download"] { _ = try fileCommand(device, "mkdir -p /sdcard/Download") }
        let path = try unusedPath(device, folder + [url.lastPathComponent])
        _ = try Command.run(appsTool(for: device), ["-s", device.adbSerial, "push", url.path, path], timeout: 600).requireSuccess()
    }

    public func download(_ parts: [String], from device: Device, to file: URL) async throws {
        guard !parts.isEmpty, file.isFileURL else { throw MirrorError.protocolError }
        let remote = try AndroidFile.path(parts)
        let temp = file.deletingLastPathComponent().appendingPathComponent(".pm-" + UUID().uuidString)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: temp) }
        _ = try Command.run(appsTool(for: device), ["-s", device.adbSerial, "pull", remote, temp.path], timeout: 600).requireSuccess()
        if fm.fileExists(atPath: file.path) { _ = try fm.replaceItemAt(file, withItemAt: temp) }
        else { try fm.moveItem(at: temp, to: file) }
    }

    public func createFolder(_ name: String, in folder: [String], on device: Device) async throws {
        let path = try AndroidFile.path(folder + [name])
        _ = try fileCommand(device, "mkdir " + AndroidFile.quote(path))
    }

    public func rename(_ item: AndroidFile, to name: String, in folder: [String], on device: Device) async throws {
        let before = try AndroidFile.path(folder + [item.name])
        let after = try unusedPath(device, folder + [name])
        _ = try fileCommand(device, "mv -n \(AndroidFile.quote(before)) \(AndroidFile.quote(after)) && [ ! -e \(AndroidFile.quote(before)) ]")
    }

    public func delete(_ item: AndroidFile, in folder: [String], on device: Device) async throws {
        let path = try AndroidFile.path(folder + [item.name])
        _ = try fileCommand(device, (item.directory ? "rmdir " : "rm ") + AndroidFile.quote(path))
    }
}
