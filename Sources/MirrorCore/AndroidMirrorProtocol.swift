import CoreMedia
import Foundation

public struct AndroidMirrorSize: Equatable, Sendable {
    public let width: Int
    public let height: Int

    init?(width: Int, height: Int) {
        guard (1...4096).contains(width), (1...4096).contains(height), width * height <= 8_500_000 else { return nil }
        self.width = width
        self.height = height
    }

    func pixel(_ point: CGPoint) -> (Int, Int)? {
        guard point.x.isFinite, point.y.isFinite, (0...1).contains(point.x), (0...1).contains(point.y) else { return nil }
        return (min(width - 1, Int(point.x * CGFloat(width))), min(height - 1, Int(point.y * CGFloat(height))))
    }
}

public enum AndroidMirrorKey: UInt32, Sendable {
    case back = 4, home = 3, overview = 187, sleep = 223, wake = 224
    case tab = 61, space = 62, forwardDelete = 112, pageUp = 92, pageDown = 93, lineStart = 122, lineEnd = 123
    case volumeUp = 24, volumeDown = 25, mute = 164, power = 26, enter = 66, backspace = 67
    case up = 19, down = 20, left = 21, right = 22, playPause = 85, notifications = 83
}

public enum AndroidControl: Equatable, Sendable {
    case key(AndroidMirrorKey, shift: Bool = false), character(String), undo, redo
    case notifications, quickSettings, collapse, rotate, display(on: Bool)

    // Panel and display operations affect the physical phone, not a virtual app display.
    var requiresMainDisplay: Bool {
        switch self {
        case .notifications, .quickSettings, .collapse, .rotate, .display,
             .key(.power, _), .key(.sleep, _), .key(.wake, _), .key(.notifications, _): return true
        default: return false
        }
    }
}

enum MirrorPacket: Equatable {
    case session(AndroidMirrorSize)
    case frame(length: Int, presentationTime: Int64, config: Bool, key: Bool)

    static let maximumFrame = 4 << 20

    static func parse(_ header: Data) throws -> Self {
        guard header.count == 12 else { throw MirrorError.protocolError }
        let fields = Array(header)
        if fields[0] & 0x80 != 0 {
            guard let size = AndroidMirrorSize(width: Int(number(fields[4..<8])), height: Int(number(fields[8..<12]))) else {
                throw MirrorError.protocolError
            }
            return .session(size)
        }
        let flags = number(fields[0..<8])
        let length = Int(number(fields[8..<12]))
        guard (1...maximumFrame).contains(length) else { throw MirrorError.protocolError }
        return .frame(length: length, presentationTime: Int64(flags & ((1 << 61) - 1)),
                      config: flags & (1 << 62) != 0, key: flags & (1 << 61) != 0)
    }

    private static func number(_ bytes: ArraySlice<UInt8>) -> UInt64 {
        bytes.reduce(0) { ($0 << 8) | UInt64($1) }
    }
}

enum MirrorError: LocalizedError {
    case unavailable, checksum, connection, protocolError, disconnected, decode, busy

    var errorDescription: String? {
        switch self {
        case .unavailable: return "缺少 Android 投屏组件。请使用完整的 PhoneMirror 应用。"
        case .checksum: return "Android 投屏组件校验失败。"
        case .connection: return "没有收到 Android 画面。请解锁手机并检查 ADB 连接，然后重试。"
        case .protocolError: return "设备返回了无效的投屏数据。"
        case .disconnected: return "Android 投屏连接已断开。"
        case .busy: return "已有投屏会话，请先结束当前投屏。"
        case .decode: return "Mac 无法解码此设备返回的投屏画面。"
        }
    }
}

enum MirrorInput {
    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }

    static func touch(_ action: UInt8, at point: CGPoint, size: AndroidMirrorSize, secondFinger: Bool = false) -> Data? {
        touch(action, at: point, size: size, pointerID: UInt64.max - (secondFinger ? 2 : 1))
    }

    static func touch(_ action: UInt8, at point: CGPoint, size: AndroidMirrorSize, pointerID: UInt64) -> Data? {
        guard (0...2).contains(action), let (x, y) = size.pixel(point) else { return nil }
        var data = Data([2, action])
        append(pointerID, to: &data)
        append(UInt32(x), to: &data)
        append(UInt32(y), to: &data)
        append(UInt16(size.width), to: &data)
        append(UInt16(size.height), to: &data)
        append(action == 1 ? UInt16(0) : .max, to: &data)
        append(UInt64(0), to: &data) // No mouse buttons; this is a touch gesture.
        return data
    }

    // scrcpy 5.1, ControlMessageReader. Character injection never writes a clipboard.
    static func command(_ command: AndroidControl) -> Data? {
        switch command {
        case let .key(key, shift): return keyCode(key.rawValue, meta: shift ? 1 : 0)
        case let .character(value):
            guard value.utf8.count == 1, let byte = value.utf8.first, (32...126).contains(byte) else { return nil }
            return Data([1, 0, 0, 0, 1, byte])
        case .undo: return keyCode(54, meta: 0x1000) // Ctrl+Z
        case .redo: return keyCode(54, meta: 0x1001) // Ctrl+Shift+Z
        case .notifications: return Data([5])
        case .quickSettings: return Data([6])
        case .collapse: return Data([7])
        case .display(let on): return Data([10, on ? 1 : 0])
        case .rotate: return Data([11])
        }
    }

    static func key(_ key: AndroidMirrorKey) -> Data { keyCode(key.rawValue) }

    private static func keyCode(_ code: UInt32, meta: UInt32 = 0) -> Data {
        var data = Data()
        for action: UInt8 in [0, 1] {
            data.append(contentsOf: [0, action])
            append(code, to: &data)
            append(UInt32(0), to: &data)
            append(meta, to: &data)
        }
        return data
    }

    static func selectAll() -> Data { keyCode(29, meta: 0x1000) } // KEYCODE_A + META_CTRL_ON

    static func paste(_ text: String, insert: Bool = true) -> Data? {
        let bytes = text.utf8
        guard !bytes.isEmpty, bytes.count <= 4096, bytes.allSatisfy({ byte in
            byte != 127 && (byte >= 32 || byte == 9 || byte == 10 || byte == 13)
        }) else { return nil }
        var data = Data([9])
        append(UInt64(0), to: &data) // No clipboard acknowledgement requested.
        data.append(insert ? 1 : 0) // Auto-sync never types into the focused field.
        append(UInt32(bytes.count), to: &data)
        data.append(contentsOf: bytes)
        return data
    }
}

/// Android MediaCodec sends Annex B. Core Media needs a format description and length-prefixed NAL units.
struct MirrorAnnexB {
    let codec: MirrorVideoCodec
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?
    private var format: CMVideoFormatDescription?
    private var synchronized = false

    init(codec: MirrorVideoCodec = .h264) { self.codec = codec }

    static func units(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var result: [Data] = []
        var start: Int?
        var index = 0
        while index + 2 < bytes.count {
            if bytes[index] == 0 && bytes[index + 1] == 0 {
                let length = bytes[index + 2] == 1 ? 3 :
                    (index + 3 < bytes.count && bytes[index + 2] == 0 && bytes[index + 3] == 1 ? 4 : 0)
                if length > 0 {
                    if let start, start < index { result.append(Data(bytes[start..<index])) }
                    start = index + length
                    index += length
                    continue
                }
            }
            index += 1
        }
        if let start, start < bytes.count { result.append(Data(bytes[start...])) }
        return result
    }

    mutating func sample(_ packet: Data, presentationTime: Int64, config: Bool, key: Bool) throws -> CMSampleBuffer? {
        let units = Self.units(packet)
        guard !units.isEmpty else { throw MirrorError.decode }
        var contents = Data()
        var isKey = key
        for unit in units {
            guard let first = unit.first else { continue }
            let hevc = codec == .h265
            let type = hevc ? (first >> 1) & 63 : first & 31
            switch type {
            case 32 where hevc:
                if vps != unit { vps = unit; format = nil; synchronized = false }
            case hevc ? 33 : 7:
                if sps != unit { sps = unit; format = nil; synchronized = false }
            case hevc ? 34 : 8:
                if pps != unit { pps = unit; format = nil; synchronized = false }
            default:
                if hevc ? (16...21).contains(type) : type == 5 { isKey = true }
                if !config {
                    withUnsafeBytes(of: UInt32(unit.count).bigEndian) { contents.append(contentsOf: $0) }
                    contents.append(unit)
                }
            }
        }
        guard !contents.isEmpty, !config, synchronized || isKey, let sps, let pps else { return nil }
        if codec == .h265 && vps == nil { return nil }
        if format == nil {
            let status = sps.withUnsafeBytes { s -> OSStatus in
                pps.withUnsafeBytes { p -> OSStatus in
                    let pointers = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
                    if let vps {
                        return vps.withUnsafeBytes { v in
                            CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault,
                                parameterSetCount: 3, parameterSetPointers: [v.bindMemory(to: UInt8.self).baseAddress!] + pointers,
                                parameterSetSizes: [vps.count, sps.count, pps.count], nalUnitHeaderLength: 4,
                                extensions: nil, formatDescriptionOut: &format)
                        }
                    }
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                        parameterSetCount: 2, parameterSetPointers: pointers, parameterSetSizes: [sps.count, pps.count],
                        nalUnitHeaderLength: 4, formatDescriptionOut: &format)
                }
            }
            guard status == noErr else { throw MirrorError.decode }
        }
        guard let format else { throw MirrorError.decode }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        guard AndroidMirrorSize(width: Int(dimensions.width), height: Int(dimensions.height)) != nil else { throw MirrorError.decode }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                blockLength: contents.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                offsetToData: 0, dataLength: contents.count, flags: 0, blockBufferOut: &block) == noErr,
              let block else { throw MirrorError.decode }
        let status = contents.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: raw.count)
        }
        guard status == noErr else { throw MirrorError.decode }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: presentationTime, timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var size = contents.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) else { throw MirrorError.decode }
        let options: CFMutableDictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(options, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        if !isKey {
            CFDictionarySetValue(options, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        synchronized = true
        return sample
    }
}
