import AVFoundation

/// One tap per phone session. The producer never waits for the movie encoder.
/// Audio is deliberately not buffered until a destination is confirmed.
public final class MirrorMovieAudio: @unchecked Sendable {
    private let lock = NSLock()
    private var active = false
    private var pcm = Data()
    private var end: TimeInterval = 0
    static let rate: Int32 = 48_000
    static let bytesPerFrame = 4 // signed 16-bit little-endian interleaved stereo

    func begin() {
        lock.withLock { pcm.removeAll(); active = true }
    }

    func offer(_ data: Data, at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !data.isEmpty, data.count % Self.bytesPerFrame == 0 else { return }
        lock.withLock {
            guard active else { return }
            let limit = Int(Self.rate) * Self.bytesPerFrame / 2
            guard data.count <= limit else { return }
            if pcm.count + data.count > limit { pcm.removeAll(keepingCapacity: true) }
            pcm.append(data)
            end = uptime
        }
    }

    func offer(_ sample: CMSampleBuffer) {
        guard lock.withLock({ active }), let block = sample.dataBuffer,
              let format = sample.formatDescription, let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              stream.mFormatID == kAudioFormatLinearPCM, stream.mSampleRate == Double(Self.rate),
              stream.mChannelsPerFrame == 2, stream.mBitsPerChannel == 16, stream.mBytesPerFrame == 4,
              stream.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0,
              stream.mFormatFlags & (kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsNonInterleaved) == 0 else { return }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0, length <= 96_000 else { return }
        var data = Data(count: length)
        let status = data.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
        }
        if status == noErr { offer(data) }
    }

    func drain(stop: Bool = false) -> (bytes: Data, end: TimeInterval) {
        lock.withLock {
            if stop { active = false }
            defer { pcm = Data() }
            return (pcm, end)
        }
    }

    static func sample(_ bytes: Data, at time: CMTime) throws -> CMSampleBuffer {
        var block: CMBlockBuffer?
        guard !bytes.isEmpty, bytes.count % bytesPerFrame == 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(rate), channels: 2, interleaved: true),
              CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes.count,
                  blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes.count,
                  flags: 0, blockBufferOut: &block) == noErr, let block else { throw MirrorAudioError.invalidStream }
        let status = bytes.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: $0.count)
        }
        var result: CMSampleBuffer?
        guard status == noErr, CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block,
            formatDescription: format.formatDescription, sampleCount: bytes.count / bytesPerFrame,
            presentationTimeStamp: time, packetDescriptions: nil, sampleBufferOut: &result) == noErr,
            let result else { throw MirrorAudioError.invalidStream }
        return result
    }
}
