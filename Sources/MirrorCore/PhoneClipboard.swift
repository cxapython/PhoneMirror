import Foundation

public enum PhoneClipboardRead: UInt8, Sendable { case current, copy, cut }
public enum PhoneClipboardResult: Equatable, Sendable {
    case text(String), empty, tooLarge, unavailable
    static func decode(_ bytes: Data, limit: Int) -> Self {
        guard !bytes.isEmpty else { return .empty }
        guard bytes.count <= limit else { return .tooLarge }
        guard let text = String(data: bytes, encoding: .utf8) else { return .unavailable }
        return .text(text)
    }
}
public typealias PhoneClipboardReply = @MainActor (PhoneClipboardResult) -> Void

// The helper's stdout switches to length-prefixed replies after READY. The
// protocol permits a single outstanding read and never logs pasteboard data.
enum IOSClipboardPacket {
    static func read(_ file: FileHandle) -> PhoneClipboardResult {
        func exact(_ count: Int) -> Data? {
            var data = Data()
            while data.count < count {
                guard let chunk = try? file.read(upToCount: count - data.count), !chunk.isEmpty else { return nil }
                data.append(chunk)
            }
            return data
        }
        guard let header = exact(4), header.prefix(2) == Data([0x43, 0x50]) else { return .unavailable }
        let size = Int(header[2]) | Int(header[3]) << 8
        guard size <= 8192, let bytes = exact(size) else { return .unavailable }
        return .decode(bytes, limit: 8192)
    }
}

// scrcpy v5: GET_CLIPBOARD with autosync disabled. A device with no text
// may send no response. Always drain the complete frame, even if too large.
enum AndroidClipboardPacket {
    static func request(_ action: PhoneClipboardRead) -> Data { Data([8, action.rawValue]) }
    static func read(_ read: (Int) throws -> Data) throws -> PhoneClipboardResult {
        guard try read(1) == Data([0]) else { throw MirrorError.protocolError }
        let header = try read(4)
        let count = header.reduce(0) { $0 << 8 | Int($1) }
        guard header.count == 4, count <= (1 << 18) - 5 else { throw MirrorError.protocolError }
        let bytes = try read(count)
        guard bytes.count == count else { throw MirrorError.protocolError }
        return .decode(bytes, limit: 4096)
    }
}
