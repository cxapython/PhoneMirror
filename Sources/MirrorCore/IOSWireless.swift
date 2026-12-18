import Foundation
import Darwin

public enum IOSWireless {
    public static func configure(_ phone: Device, enabled: Bool) async throws {
        try DeviceScanner.requireIOSDevice(phone)
        let result = try Command.run(IOSHIDControl.executable().path, [enabled ? "--wifi-enable" : "--wifi-disable", phone.serial], timeout: 75).requireSuccess()
        guard result.text.trimmingCharacters(in: .whitespacesAndNewlines) == (enabled ? "ON" : "OFF") else {
            throw CommandError.failed("未确认无线调试状态，请保持 USB 连接并重试。")
        }
    }

    public static func forget(_ phone: Device) async throws {
        try DeviceScanner.requireIOSDevice(phone)
        let out = try Command.run(IOSHIDControl.executable().path, ["--wifi-forget", phone.serial], timeout: 30).requireSuccess()
        guard out.text.hasPrefix("FORGOTTEN") else { throw CommandError.failed("未删除配对记录。") }
    }
}

// A TXT record may contain repeated authTag entries. Retain them all, even
// when more than one Mac has paired with the phone. Do not persist addresses.
struct IOSAdvertisement: Equatable {
    let identifier: String
    let tags: [String]
    init?(_ txt: Data) {
        var fields = txt[...], id: String?, values = [String]()
        while let length = fields.popFirst() {
            let n = Int(length)
            guard fields.count >= n else { return nil }
            let field = fields.prefix(n)
            fields = fields.dropFirst(n)
            guard let text = String(data: field, encoding: .utf8), !text.contains("\0"),
                  let equal = text.firstIndex(of: "=") else { continue }
            let value = String(text[text.index(after: equal)...])
            guard !value.isEmpty else { continue }
            switch text[..<equal].lowercased() {
            case "identifier": id = value
            case "authtag": values.append(value)
            default: break
            }
        }
        guard let id, !id.isEmpty, !values.isEmpty else { return nil }
        identifier = id; tags = values
    }

    static func endpoint(_ address: Data) -> String? {
        guard address.count >= 2 else { return nil }
        let family = Int32(address[address.startIndex + 1])
        let size = family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size
        guard family == AF_INET || family == AF_INET6, address.count == size else { return nil }
        var storage = sockaddr_storage()
        _ = withUnsafeMutableBytes(of: &storage) { address.copyBytes(to: $0) }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST)), port = [CChar](repeating: 0, count: Int(NI_MAXSERV))
        let result = withUnsafePointer(to: &storage) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, socklen_t(size), &host, socklen_t(NI_MAXHOST), &port, socklen_t(NI_MAXSERV), NI_NUMERICHOST | NI_NUMERICSERV)
            }
        }
        guard result == 0 else { return nil }
        let ip = String(cString: host).split(separator: "%")[0]
        let scope = family == AF_INET6 ? address.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in6.self).sin6_scope_id } : 0
        let suffix = scope == 0 ? "" : "%\(scope)"
        return (family == AF_INET ? String(ip) : "[\(ip)\(suffix)]") + ":" + String(cString: port)
    }
}

@MainActor
private final class IOSBonjour: NSObject, @preconcurrency NetServiceBrowserDelegate, @preconcurrency NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var services = [NetService]()
    private var entries = [[String]]()
    private var failed = false

    func discover() async throws -> [String] {
        browser.delegate = self
        browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        defer { browser.stop(); services.forEach { $0.stop() } }
        for i in 0..<30 {
            try await Task.sleep(for: .milliseconds(200))
            if failed || (i >= 11 && !entries.isEmpty) { break }
        }
        guard !entries.isEmpty else { throw IOSHIDControl.failure("WIFI_MISSING") }
        return entries.sorted { $0[0].hasPrefix("[") == false && $1[0].hasPrefix("[") }.prefix(64).flatMap { $0 }
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) { failed = true }
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard services.count < 64 else { return }
        services.append(service); service.delegate = self; service.resolve(withTimeout: 5)
    }
    func netServiceDidResolveAddress(_ service: NetService) {
        guard let data = service.txtRecordData(), let record = IOSAdvertisement(data) else { return }
        for address in service.addresses ?? [] {
            guard let value = IOSAdvertisement.endpoint(address) else { continue }
            for tag in record.tags where entries.count < 64 {
                let entry = [value, record.identifier, tag]
                if !entries.contains(entry) { entries.append(entry) }
            }
        }
    }
}

extension IOSHIDControl {
    public func mirrorUSB(_ phone: Device, settings: IOSVideoSettings,
                          releasing: IOSHIDStreamConflict? = nil,
                          video: @escaping @Sendable (IOSMirrorSession.Event) -> Void,
                          onExit: @escaping @MainActor () -> Void) async throws {
        try DeviceScanner.requireIOSDevice(phone)
        try await start(helper: Self.executable(), serial: phone.serial, releasing: releasing, video: video,
                        videoOptions: [String(settings.bitrate)], onExit: onExit)
    }

    public func mirrorWiFi(_ phone: Device, settings: IOSVideoSettings,
                           releasing: IOSHIDStreamConflict? = nil,
                           video: @escaping @Sendable (IOSMirrorSession.Event) -> Void,
                           onExit: @escaping @MainActor () -> Void) async throws {
        try DeviceScanner.requireIOSDevice(phone)
        let endpoints = try await IOSBonjour().discover()
        try Task.checkCancellation()
        try await start(helper: Self.executable(), serial: phone.serial, releasing: releasing, video: video,
                        videoOptions: [String(settings.bitrate)] + endpoints, onExit: onExit)
    }
}

extension DeviceScanner {
    public func sharingApps(_ device: Device) async throws -> [IOSAppPackage] {
        try Self.requireIOSDevice(device)
        let out = try Command.run(IOSHIDControl.executable().path, ["--sharing", device.serial], timeout: 20, maximumOutput: 4 << 20).requireSuccess()
        return try IOSAppPackage.parse(out.stdout)
    }
    public func share(_ url: URL, with app: IOSAppPackage, on device: Device) async throws {
        try Self.requireIOSDevice(device)
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard url.isFileURL, url.pathExtension.lowercased() != "ipa" else { throw CommandError.failed("IPA 请从应用管理导入 LiveContainer。") }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize else { throw CommandError.failed("请选择普通文件。") }
        let out = try Command.run(IOSHIDControl.executable().path, ["--upload", device.serial, app.id, url.path], timeout: 900).requireSuccess()
        guard out.text.trimmingCharacters(in: .whitespacesAndNewlines) == "SAVED \(size)" else { throw CommandError.failed("未确认接收文件的大小。") }
    }
}
