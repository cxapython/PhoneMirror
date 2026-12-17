import Foundation

public enum Platform: String, CaseIterable, Codable, Sendable {
    case android = "Android"
    case ios = "iOS"
}

public enum Connection: String, Codable, Sendable {
    case connected, authorizationRequired, offline, unavailable

    public var title: String {
        switch self {
        case .connected: return "已连接"
        case .authorizationRequired: return "待授权"
        case .offline: return "离线"
        case .unavailable: return "需检查"
        }
    }
}

public struct Device: Identifiable, Codable, Equatable, Sendable {
    public var id: String { "\(platform.rawValue):\(serial)" }
    public let platform: Platform
    public let serial: String
    public let name: String
    public let model: String?
    public let systemVersion: String?
    public let connection: Connection
    public let hint: String?
    public let androidTransport: String?

    // ADB reports the USB path independently of the hardware serial.
    let androidUSB: Bool?
    public var isUSBAndroid: Bool { platform == .android && androidUSB == true }

    public var isWiFiAndroid: Bool {
        platform == .android && (adbSerial.contains(":") || adbSerial.contains("._adb-tls-connect._tcp"))
    }

    var adbSerial: String { androidTransport ?? serial }

    init(platform: Platform, serial: String, name: String, model: String?, systemVersion: String?,
         connection: Connection, hint: String?, androidTransport: String? = nil, androidUSB: Bool? = nil) {
        self.platform = platform
        self.serial = serial
        self.name = name
        self.model = model
        self.systemVersion = systemVersion
        self.connection = connection
        self.hint = hint
        self.androidTransport = androidTransport
        self.androidUSB = androidUSB
    }
}

public struct ToolStatus: Codable, Sendable {
    public let platform: Platform
    public let paths: [String]
    public let failure: String?
}

public struct ScanReport: Codable, Sendable {
    public let devices: [Device]
    public let tools: [ToolStatus]
    public let timestamp: Date
}

extension Device {
    public func named(_ nickname: String) -> Device {
        guard !nickname.isEmpty else { return self }
        return Device(platform: platform, serial: serial, name: nickname, model: model, systemVersion: systemVersion,
                      connection: connection, hint: hint, androidTransport: androidTransport, androidUSB: androidUSB)
    }
}
