import AVFoundation
import Foundation

public enum AndroidAudioRoute: String, Sendable, CaseIterable {
    case mac = "仅 Mac", both = "手机和 Mac"

    var options: [String] {
        switch self {
        case .mac: return ["audio_codec=raw", "audio_source=output"]
        case .both: return ["audio_codec=raw", "audio_source=playback", "audio_dup=true"]
        }
    }
}

enum MirrorAudioError: LocalizedError {
    case unavailable, invalidStream, output

    var errorDescription: String? {
        switch self {
        case .unavailable: return "手机未提供音频。需要 Android 11 或更新版本；请解锁手机后重试。"
        case .invalidStream: return "设备返回了无效的 Android 音频数据。"
        case .output: return "Mac 无法播放 Android 音频。请检查系统声音输出后重试。"
        }
    }
}

enum MirrorAudioPCM {
    // scrcpy 5 audio_codec=raw: 48 kHz, stereo, signed 16-bit little-endian interleaved PCM.
    static let sampleRate = 48_000.0
    static let bytesPerFrame = 4
    static let maximumPacket = 1024 * bytesPerFrame

    static func validateCodec(_ data: Data) throws {
        if data == Data([0, 0, 0, 0]) { throw MirrorAudioError.unavailable }
        guard data == Data([0, 0x72, 0x61, 0x77]) else { throw MirrorAudioError.invalidStream }
    }

    static func packetLength(_ header: Data) throws -> Int {
        // The raw stream uses the normal 12-byte frame header, but sends no session or config frames.
        guard header.count == 12, let first = header.first, first & 0xe0 == 0 else { throw MirrorAudioError.invalidStream }
        let length = header.suffix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard (bytesPerFrame...maximumPacket).contains(length), length % bytesPerFrame == 0 else {
            throw MirrorAudioError.invalidStream
        }
        return length
    }

    static func fill(_ buffer: AVAudioPCMBuffer, with data: Data) {
        let frames = data.count / bytesPerFrame
        buffer.frameLength = AVAudioFrameCount(frames)
        let channels = buffer.floatChannelData!
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for n in 0..<frames {
                let i = n * bytesPerFrame
                let left = UInt16(bytes[i]) | (UInt16(bytes[i + 1]) << 8)
                let right = UInt16(bytes[i + 2]) | (UInt16(bytes[i + 3]) << 8)
                channels[0][n] = Float(Int16(bitPattern: left)) / 32768
                channels[1][n] = Float(Int16(bitPattern: right)) / 32768
            }
        }
    }
}

final class MirrorAudioRun: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

/// Owned by the audio queue. The audio completion callback only accounts for consumed buffers.
final class MirrorAudioPlayer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    let format: AVAudioFormat
    private let lock = NSLock()
    private var queuedFrames = 0
    private static let maximumQueuedFrames = 8192

    init() throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: MirrorAudioPCM.sampleRate, channels: 2) else {
            throw MirrorAudioError.output
        }
        self.format = format
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do { try engine.start() }
        catch { throw MirrorAudioError.output }
    }

    func enqueue(_ data: Data) throws {
        let frames = data.count / MirrorAudioPCM.bytesPerFrame
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
            throw MirrorAudioError.output
        }
        MirrorAudioPCM.fill(buffer, with: data)
        try enqueue(buffer)
    }

    func enqueue(_ buffer: AVAudioPCMBuffer) throws {
        guard engine.isRunning else { throw MirrorAudioError.output }
        let frames = Int(buffer.frameLength)
        guard lock.withLock({
            guard queuedFrames + frames <= Self.maximumQueuedFrames else { return false }
            queuedFrames += frames
            return true
        }) else { return } // Drop frames rather than let delayed playback or memory usage build up.
        player.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.queuedFrames -= frames }
        }
        // Start with about 43 ms buffered to absorb normal arrival jitter without adding much delay.
        if !player.isPlaying, lock.withLock({ queuedFrames >= 2048 }) { player.play() }
    }

    func stop() {
        player.stop()
        engine.stop()
    }
}
