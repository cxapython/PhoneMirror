import Foundation

/// A snapshot of the selected phone's CoreDevice streams, never a licence to stop a later session.
public struct IOSHIDStreamConflict: LocalizedError, Equatable, Sendable {
    let serial: String
    let fingerprint: String
    let audio: Int
    let video: Int
    let duration: Int?
    let previousSession: Bool
    let changed: Bool

    init?(_ response: String, serial: String, recent: [String], changed: Bool) {
        let fields = response.split(separator: " ").map(String.init)
        guard fields.count == 6, fields[0] == "BUSY",
              fields[1].utf8.count == 64, fields[1].allSatisfy(\.isHexDigit),
              let audio = Int(fields[2]), (0...1024).contains(audio),
              let video = Int(fields[3]), (0...1024).contains(video), audio + video > 0,
              fields[4] == "-" || (Int(fields[4]) ?? -1) >= 0,
              fields[5] == "-" || UUID(uuidString: fields[5]) != nil else { return nil }
        self.serial = serial
        self.fingerprint = fields[1]
        self.audio = audio
        self.video = video
        self.duration = Int(fields[4])
        self.previousSession = UUID(uuidString: fields[5]).map { recent.contains($0.uuidString) } ?? false
        self.changed = changed
    }

    public var errorDescription: String? {
        let reason = changed ? "占用会话已变化，请重新确认。" : (previousSession
            ? "检测到 PhoneMirror 上次连接的屏幕流，可能尚未释放。"
            : "CoreDevice 屏幕流已占用，可能是之前的连接或其他应用。")
        var details = "视频 \(video) 路 · 音频 \(audio) 路"
        if let seconds = duration {
            let hours = seconds / 3600
            let prefix = hours > 0 ? "\(hours) 小时 " : ""
            details += " · 最长已运行 \(prefix)\(seconds / 60 % 60) 分 \(seconds % 60) 秒（检测时）"
        } else {
            details += " · 时长未知"
        }
        return reason + "\n" + details
    }
}
