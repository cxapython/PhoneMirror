import CryptoKit
import Foundation
import dnssd

public enum AndroidTools {
    public static let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PhoneMirror/platform-tools-37.0.0", isDirectory: true)
    public static var adb: URL { directory.appendingPathComponent("adb") }
    private static let archive = URL(string: "https://dl.google.com/android/repository/platform-tools_r37.0.0-darwin.zip")!

    public static func install() async throws {
        try await install(to: directory)
    }

    static func install(to destination: URL) async throws {
        let (file, response) = try await URLSession.shared.download(from: archive)
        defer { try? FileManager.default.removeItem(at: file) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw CommandError.failed("Google 平台工具下载失败") }
        try Task.checkCancellation()
        try unpack(file, to: destination)
    }

    static func unpack(_ file: URL, to destination: URL) throws {
        let fm = FileManager.default
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() ==
                "094a1395683c509fd4d48667da0d8b5ef4d42b2abfcd29f2e8149e2f989357c7" else {
            throw CommandError.failed("Platform-Tools 校验失败，未安装。")
        }
        let staging = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        _ = try Command.run("/usr/bin/ditto", ["-x", "-k", file.path, staging.path], timeout: 30).requireSuccess()
        let source = staging.appendingPathComponent("platform-tools")
        let version = try Command.run(source.appendingPathComponent("adb").path, ["version"]).requireSuccess()
        guard version.text.contains("37.0.0") else { throw CommandError.failed("ADB 版本检查未通过") }
        if fm.fileExists(atPath: destination.path) { _ = try fm.replaceItemAt(destination, withItemAt: source) }
        else { try fm.moveItem(at: source, to: destination) }
    }
}

public struct AndroidPairing: Sendable {
    public let service = "studio-" + UUID().uuidString.prefix(12)
    let password = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16)
    public init() {}
    public var payload: String { "WIFI:T:ADB;S:\(service);P:\(password);;" }
}

struct AndroidEndpoint: Equatable {
    let host: String
    let port: UInt16
    var address: String { "\(host):\(port)" }
    init?(_ raw: String) {
        let pair = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        guard pair.count == 2, let port = UInt16(pair[1]), port != 0, String(port) == pair[1] else { return nil }
        let octets = pair[0].split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4, octets.allSatisfy({ part in UInt8(part).map { String($0) == part } == true }) else { return nil }
        host = String(pair[0]); self.port = port
    }
    static func services(_ text: String, pairing: Bool) -> [(name: String, endpoint: Self)] {
        let kind = pairing ? "_adb-tls-pairing._tcp" : "_adb-tls-connect._tcp"
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 3, fields[1] == kind || fields[1] == kind + ".",
                  let address = Self(String(fields[2])) else { return nil }
            return (String(fields[0]), address)
        }
    }
}

// Older adb servers may keep the previous wireless-debugging port after a
// restart. Resolve only this service instance and keep the paired IPv4 address.
private func currentConnectPort(_ name: String) async -> UInt16? {
    await withCheckedContinuation { result in
        DispatchQueue.global(qos: .utility).async {
            var port: UInt16 = 0
            let resolved = withUnsafeMutablePointer(to: &port) { value -> UInt16? in
                var ref: DNSServiceRef?
                let status = DNSServiceResolve(&ref, 0, 0, name, "_adb-tls-connect._tcp", "local.",
                    { _, _, _, error, _, _, port, _, _, context in
                        if error == 0 { context?.assumingMemoryBound(to: UInt16.self).pointee = UInt16(bigEndian: port) }
                    }, value)
                guard status == 0, let ref else { return nil }
                defer { DNSServiceRefDeallocate(ref) }
                var fd = pollfd(fd: DNSServiceRefSockFD(ref), events: Int16(POLLIN), revents: 0)
                guard poll(&fd, 1, 2500) > 0, fd.revents & Int16(POLLIN) != 0,
                      DNSServiceProcessResult(ref) == 0, value.pointee != 0 else { return nil }
                return value.pointee
            }
            result.resume(returning: resolved)
        }
    }
}

extension DeviceScanner {
    private func services(pairing: Bool) throws -> [(name: String, endpoint: AndroidEndpoint)] {
        let out = try Command.run(androidToolPath(), ["mdns", "services"]).requireSuccess()
        return AndroidEndpoint.services(out.text, pairing: pairing)
    }

    public func waitForQR(_ qr: AndroidPairing) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(90)
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let match = try services(pairing: true).first(where: { $0.name == qr.service }) {
                return try await pair(match.endpoint, password: String(qr.password))
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw CommandError.failed("没有收到扫码请求，请检查同一 Wi-Fi 及本地网络权限，或改用六位码。")
    }

    public func pairAndroid(_ address: String, code: String) async throws -> String {
        guard let endpoint = AndroidEndpoint(address), code.wholeMatch(of: #/^[0-9]{6}$/#) != nil else {
            throw CommandError.failed("需要手机配对弹窗中的 IPv4:端口 和六位数字。")
        }
        return try await pair(endpoint, password: code)
    }

    private func pair(_ endpoint: AndroidEndpoint, password: String) async throws -> String {
        let result = try Command.run(androidToolPath(), ["pair", endpoint.address], timeout: 20, inputLine: password)
        guard result.status == 0, result.text.contains("Successfully paired") else {
            throw CommandError.failed("配对失败，请重新打开手机上的配对窗口并核对端口。")
        }
        return try await connectAfterPairing(endpoint)
    }

    // ADB can auto-connect on the new port while its mDNS list still shows the old one.
    private func activeWirelessAddress(_ paired: AndroidEndpoint, service: String) -> String? {
        guard let adb = try? androidToolPath(),
              let list = try? Command.run(adb, ["devices", "-l"], timeout: 2).requireSuccess() else { return nil }
        for device in Self.androidDevices(list.text) where device.connection == .connected && device.isWiFiAndroid {
            let address = device.adbSerial
            let named = address == service + "._adb-tls-connect._tcp." || address == service + "._adb-tls-connect._tcp"
            if !named {
                guard let live = AndroidEndpoint(address), live.host == paired.host,
                      live.port != paired.port, live.port != 5555 else { continue }
            }
            guard let result = try? Command.run(adb, ["-s", address, "shell", "getprop", "ro.serialno"], timeout: 2).requireSuccess() else { continue }
            let serial = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !serial.isEmpty, service.hasPrefix("adb-\(serial)-") { return named ? paired.host : address }
        }
        return nil
    }

    func connectAfterPairing(_ paired: AndroidEndpoint,
                             resolve: (String) async -> UInt16? = currentConnectPort) async throws -> String {
        var attempted = Set<UInt16>()
        var refreshed = false
        for attempt in 0..<6 {
            try await Task.sleep(for: .milliseconds(750))
            guard let targets = try? services(pairing: false).filter({ $0.endpoint.host == paired.host }),
                  targets.count == 1, let target = targets.first, target.endpoint != paired else { continue }
            try Task.checkCancellation()
            if let live = activeWirelessAddress(paired, service: target.name) { return "已连接 \(live)" }
            guard attempted.insert(target.endpoint.port).inserted || attempt == 5 else { continue }
            if let message = try? await connectAndroid(target.endpoint.address) { return message }
            guard !refreshed else { continue }
            refreshed = true
            try Task.checkCancellation()
            guard let current = await resolve(target.name), current != 0, current != paired.port,
                  attempted.insert(current).inserted else { continue }
            try Task.checkCancellation()
            if let message = try? await connectAndroid("\(paired.host):\(current)") { return message }
        }
        try Task.checkCancellation()
        return "已配对，但未连上。无需重新配对，请在「连接」中填写无线调试主页当前的 IP 和端口，不要用配对码弹窗的端口。"
    }

    public func connectAndroid(_ address: String) async throws -> String {
        guard let target = AndroidEndpoint(address) else { throw CommandError.failed("请输入 IPv4:端口") }
        let adb = try androidToolPath()
        let result = try Command.run(adb, ["connect", target.address], timeout: 10).requireSuccess()
        guard result.text.hasPrefix("connected to ") || result.text.hasPrefix("already connected to ") else {
            throw CommandError.failed("连接未成功，请检查 Wi-Fi 和连接端口（不是配对端口）。")
        }
        let state = try Command.run(adb, ["-s", target.address, "get-state"]).requireSuccess()
        guard state.text.trimmingCharacters(in: .whitespacesAndNewlines) == "device" else { throw CommandError.failed("请在手机确认调试授权") }
        return "已连接 \(target.address)"
    }

    public func usbToWiFi(_ device: Device) async throws -> String {
        let adb = try appsTool(for: device)
        guard device.isUSBAndroid else { throw CommandError.failed("请先通过 USB 连接") }
        let output = try Command.run(adb, ["-s", device.adbSerial, "shell", "ip -o -4 addr show wlan0"]).requireSuccess()
        guard let ip = output.text.firstMatch(of: #/\binet ([0-9.]+)\//#).map({ String($0.1) }),
              let endpoint = AndroidEndpoint(ip + ":5555") else { throw CommandError.failed("未找到 wlan0 地址，请先让手机连接 Wi-Fi。") }
        _ = try Command.run(adb, ["-s", device.adbSerial, "tcpip", "5555"], timeout: 10).requireSuccess()
        for _ in 0..<5 {
            try await Task.sleep(for: .seconds(1))
            guard let status = try? await connectAndroid(endpoint.address) else { continue }
            let serial = try Command.run(adb, ["-s", endpoint.address, "shell", "getprop", "ro.serialno"]).requireSuccess()
            guard serial.text.trimmingCharacters(in: .whitespacesAndNewlines) == device.serial else {
                _ = try? Command.run(adb, ["disconnect", endpoint.address])
                throw CommandError.failed("无线设备标识不一致，已断开该地址。请保留 USB 连接。")
            }
            return status + "，已核对设备。可拔线后重新打开投屏。"
        }
        throw CommandError.failed("已请求开启 TCP 5555，但无线连接未确认，请保留数据线。可在「连接 Android → USB → Wi-Fi」切回 USB。")
    }

    public func restoreUSB(_ device: Device) async throws -> String {
        _ = try Command.run(appsTool(for: device), ["-s", device.adbSerial, "usb"], timeout: 10).requireSuccess()
        return "已请求重启为 USB 调试。请插上数据线并刷新。"
    }
}
