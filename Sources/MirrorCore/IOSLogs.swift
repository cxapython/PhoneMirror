import Foundation

extension DeviceScanner {
    public func readIOSLogs(of device: Device, level: DeviceLogLevel) async throws -> DeviceLogSnapshot {
        try Self.requireIOSDevice(device)
        let syslog = try tool("idevicesyslog", override: overrides.ideviceSyslog)
        let output = try Command.run(syslog, ["-u", device.serial, "-x", "--no-colors"],
                                     timeout: 3, maximumOutput: 8 << 20, sampleUntilDeadline: true).requireSuccess()
        try Task.checkCancellation()
        let text = output.text
        // idevicesyslog emits its disconnect marker on SIGTERM too, including a normal sample end.
        if !output.reachedSampleDeadline, text.split(whereSeparator: \.isNewline).contains(where: { $0.hasPrefix("[disconnected:") }) {
            throw CommandError.failed("读取日志时 iPhone 已断开。")
        }
        return DeviceLogSnapshot(lines: Self.filterIOSLogs(text, level: level), capturedAt: Date())
    }

    static func filterIOSLogs(_ text: String, level: DeviceLogLevel) -> [String] {
        let header = #/^\S+\s+\d+\s+\d{2}:\d{2}:\d{2}(?:\.\d+)?\s+.*?\[\d+\]\s+<([A-Za-z]+)>:/#
        return text.split(whereSeparator: \.isNewline).lazy.filter { line in
            if line.hasPrefix("[connected:") || line.hasPrefix("[disconnected:") { return false }
            if level == .verbose { return true }
            guard let match = line.prefixMatch(of: header) else { return false }
            let severity: DeviceLogLevel
            switch match.1.lowercased() {
            case "debug": severity = .debug
            case "info", "notice", "default": severity = .info
            case "warning", "warn": severity = .warning
            case "error", "fault", "critical", "alert", "emergency": severity = .error
            default: return false
            }
            return severity.rank >= level.rank
        }.suffix(DeviceLogSnapshot.lineLimit).map(String.init)
    }
}
