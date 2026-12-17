import CryptoKit
import Foundation

public struct AndroidVideoSettings: Equatable, Codable, Sendable {
    public var quality = MirrorQuality.balanced
    public var codec = MirrorVideoCodec.h264
    public var custom = false
    public var maxSize = 1280
    public var fps = 30
    public var mbps = 4
    public var encoder: String?
    public init() {}

    func options() throws -> [String] {
        var options = quality.options(codec: codec)
        if custom {
            guard (320...3840).contains(maxSize), (1...120).contains(fps), (1...80).contains(mbps) else {
                throw CommandError.failed("请检查长边、帧率和码率范围。")
            }
            options = [options[0], "max_size=\(maxSize)", "max_fps=\(fps)", "video_bit_rate=\(mbps * 1_000_000)"]
        }
        if let encoder {
            guard encoder.wholeMatch(of: #/^[a-zA-Z0-9_.-]{1,160}$/#) != nil else { throw MirrorError.protocolError }
            options.append("video_encoder=\(encoder)")
        }
        return options
    }
}

public struct AndroidEncoder: Equatable, Sendable, Identifiable {
    public let codec: MirrorVideoCodec
    public let name: String
    public let hardware: Bool
    public var id: String { codec.rawValue + ":" + name }

    static func parse(_ raw: String) -> [Self] {
        raw.split(whereSeparator: \.isNewline).compactMap { line -> Self? in
            guard !line.contains("alias for"), let match = line.firstMatch(of: #/--video-codec=(h264|h265)\s+--video-encoder=([A-Za-z0-9_.-]+)(?:\s|$)/#),
                  let codec = MirrorVideoCodec(rawValue: String(match.1)) else { return nil }
            return Self(codec: codec, name: String(match.2), hardware: line.contains("(hw)"))
        }.sorted { a, b in
            if a.hardware != b.hardware { return a.hardware }
            if a.codec != b.codec { return a.hardware ? a.codec == .h265 : a.codec == .h264 }
            return a.name < b.name
        }
    }
}

extension AndroidMirrorSession {
    static func stageServer(_ server: URL, adb: String, serial: String, remote: String) throws {
        let source = try FileHandle(forReadingFrom: server)
        defer { try? source.close() }
        guard let jar = try source.read(upToCount: 1_048_577), !jar.isEmpty, jar.count <= 1_048_576,
              SHA256.hash(data: jar).map({ String(format: "%02x", $0) }).joined() == Self.checksum else { throw MirrorError.checksum }
        _ = try Command.run(adb, ["-s", serial, "push", server.path, remote], timeout: 8).requireSuccess()
    }
}

extension DeviceScanner {
    private func listWithServer(_ device: Device, option: String) throws -> String {
        let adb = try appsTool(for: device)
        guard let server = AndroidMirrorSession.locateServer() else { throw MirrorError.unavailable }
        let remote = "/data/local/tmp/phone-list-\(UUID().uuidString).jar"
        let selector = ["-s", device.adbSerial]
        defer {
            // Also clean up if the sheet was closed while reading the list.
            DispatchQueue.global().async { _ = try? Command.run(adb, selector + ["shell", "rm", "-f", remote]) }
        }
        try AndroidMirrorSession.stageServer(server, adb: adb, serial: device.adbSerial, remote: remote)
        return try Command.run(adb, selector + ["shell", "CLASSPATH=\(remote)", "app_process", "/", "com.genymobile.scrcpy.Server",
                                                 AndroidMirrorSession.version, "cleanup=false", option], timeout: 20).requireSuccess().text
    }

    public func encoders(_ device: Device) async throws -> [AndroidEncoder] {
        let result = AndroidEncoder.parse(try listWithServer(device, option: "list_encoders=true"))
        guard !result.isEmpty else { throw CommandError.failed("没有检测到兼容的编码器，请手动选择 H.264。") }
        return result
    }

    public func launchers(_ device: Device) async throws -> [String: String] {
        let output = try listWithServer(device, option: "list_apps=true")
        var names = [String: String]()
        for row in output.split(whereSeparator: \.isNewline) {
            let line = row.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("["), let package = line.split(whereSeparator: \.isWhitespace).last,
                  AndroidAppPackage.valid(String(package)) else { continue }
            let label = line.dropLast(package.count).drop(while: { $0 == "*" || $0 == " " || $0 == "-" })
            names[String(package)] = label.trimmingCharacters(in: .whitespaces)
        }
        return names
    }

    public func launchAndroid(_ package: String, on device: Device) async throws {
        guard AndroidAppPackage.valid(package) else { throw MirrorError.protocolError }
        let result = try Command.run(appsTool(for: device), ["-s", device.adbSerial, "shell", "am", "start", "-W", "-a",
             "android.intent.action.MAIN", "-c", "android.intent.category.LAUNCHER", "-p", package], timeout: 18).requireSuccess()
        guard result.text.contains("Status: ok") else { throw CommandError.failed("未确认启动，应用可能没有桌面入口。") }
    }

    public func androidDiagnostics(_ device: Device) async throws -> String {
        let adb = try appsTool(for: device)
        let args = ["-s", device.adbSerial, "shell"]
        let brand = try Command.run(adb, args + ["getprop ro.product.manufacturer; getprop ro.product.brand; getprop ro.miui.ui.version.name; getprop ro.mi.os.version.name"]).requireSuccess().text
        let props = brand.split(whereSeparator: \.isNewline).joined(separator: " · ")
        let isMI = ["xiaomi", "redmi", "poco", "miui", "hyperos"].contains { props.lowercased().contains($0) }
        let grants = try Command.run(adb, args + ["dumpsys package com.android.shell | grep -E 'INJECT_EVENTS|INSTALL_PACKAGES'"]).text
        func check(_ key: String) -> String {
            if grants.contains("android.permission.\(key): granted=true") { return "已授予" }
            if grants.contains("android.permission.\(key): granted=false") { return "未授予" }
            return "系统未报告"
        }
        return "\(props)\nADB 已授权 · \(device.isWiFiAndroid ? "无线" : "有线")\n输入事件：\(check("INJECT_EVENTS"))\n安装应用：\(check("INSTALL_PACKAGES"))\n\n" +
            (isMI ? "小米 / Redmi：若能看不能点，请检查「开发者选项 → USB 调试（安全设置）」；APK 安装受阻时检查「USB 安装」。修改后重新连接。" : "若能看不能点，请检查开发者选项中的调试权限及投屏窗口的「允许鼠标控制」。") +
            "\n以上是系统权限记录，无法保证厂商额外开关已开启。诊断不会模拟点击。"
    }
}
