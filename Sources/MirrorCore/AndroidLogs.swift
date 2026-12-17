import Foundation

public enum DeviceLogLevel: String, CaseIterable, Identifiable, Sendable {
    case verbose = "V", debug = "D", info = "I", warning = "W", error = "E"

    public var id: Self { self }

    var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    public var title: String {
        switch self {
        case .verbose: return "全部"
        case .debug: return "调试及以上"
        case .info: return "信息及以上"
        case .warning: return "警告及以上"
        case .error: return "错误及以上"
        }
    }
}

public struct DeviceLogSnapshot: Sendable {
    public static let lineLimit = 500
    public let lines: [String]
    public let capturedAt: Date
}

public typealias AndroidLogLevel = DeviceLogLevel
public typealias AndroidLogSnapshot = DeviceLogSnapshot

extension DeviceScanner {
    public func readAndroidLogs(of device: Device, level: AndroidLogLevel) async throws -> AndroidLogSnapshot {
        guard device.platform == .android, device.connection == .connected else {
            throw CommandError.failed("请选择已连接并授权的 Android 设备")
        }
        let adb = try tool("adb", override: overrides.adb)
        let output = try Command.run(adb, ["-s", device.adbSerial, "logcat", "-b", "main", "-d", "-t",
                                          String(AndroidLogSnapshot.lineLimit), "-v", "threadtime", "*:\(level.rawValue)"],
                                     timeout: 8, maximumOutput: 4 << 20).requireSuccess()
        try Task.checkCancellation()
        let lines = output.text.split(whereSeparator: \.isNewline).lazy
            .filter { !$0.hasPrefix("--------- beginning of ") }
            .suffix(AndroidLogSnapshot.lineLimit).map(String.init)
        return AndroidLogSnapshot(lines: Array(lines), capturedAt: Date())
    }
}
