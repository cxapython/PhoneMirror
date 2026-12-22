import AVFoundation

/// The negotiated system audio RTP track carries one low-delay AAC packet per 10 ms.
final class IOSStreamDecoder {
    private let converter: AVAudioConverter
    private let input: AVAudioCompressedBuffer

    init(output: AVAudioFormat) throws {
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatMPEG4AAC_ELD,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 480, mBytesPerFrame: 0,
            mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        guard let format = AVAudioFormat(streamDescription: &description),
              let converter = AVAudioConverter(from: format, to: output) else { throw MirrorAudioError.invalidStream }
        self.converter = converter
        input = AVAudioCompressedBuffer(format: format, packetCapacity: 1, maximumPacketSize: 4096)
    }

    func decode(_ data: Data) throws -> AVAudioPCMBuffer? {
        guard (1...4096).contains(data.count), let packet = input.packetDescriptions,
              let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 480) else {
            throw MirrorAudioError.invalidStream
        }
        data.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: data.count)
        input.byteLength = UInt32(data.count)
        input.packetCount = 1
        packet.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 480,
                                                       mDataByteSize: UInt32(data.count))
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { [input] _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        guard status != .error else { converter.reset(); throw MirrorAudioError.invalidStream }
        return output.frameLength > 0 ? output : nil
    }
}

// Wait for real playback. On a silent phone, volume keys can adjust the ringer.
struct IOSVolumeGate {
    let started: TimeInterval
    private var audiblePackets = 0
    private var triggered = false

    init(started: TimeInterval) { self.started = started }

    mutating func ready(_ buffer: AVAudioPCMBuffer, at now: TimeInterval) -> Bool {
        guard !triggered, now - started >= 3, let channels = buffer.floatChannelData else { return false }
        let audible = (0..<Int(buffer.format.channelCount)).contains { channel in
            UnsafeBufferPointer(start: channels[channel], count: Int(buffer.frameLength)).contains { abs($0) > 0.0001 }
        }
        audiblePackets = audible ? audiblePackets + 1 : 0
        triggered = audiblePackets >= 5
        return triggered
    }
}

/// All decoder and engine state stays on the audio queue. Backlog cannot stall the video reader.
public final class IOSStreamAudio: @unchecked Sendable {
    private let queue = DispatchQueue(label: "PhoneMirror.ios.audio", qos: .userInitiated)
    private let slots = DispatchSemaphore(value: 12)
    private var player: MirrorAudioPlayer?
    private var decoder: IOSStreamDecoder?
    private var unavailable = false
    private var errors = 0
    private var failure: (@MainActor @Sendable (String) -> Void)?
    private var gate: IOSVolumeGate?
    private var onAudible: (@MainActor @Sendable () -> Void)?
    @MainActor private var generation = 0
    @MainActor private var volumeRevision = 0

    @MainActor public func whenAudible(_ action: (@MainActor @Sendable () -> Void)?) {
        volumeRevision += 1
        let revision = volumeRevision
        queue.async { [self] in
            onAudible = nil
            gate = nil
            guard player != nil, let action else { return }
            gate = IOSVolumeGate(started: ProcessInfo.processInfo.systemUptime)
            onAudible = { [weak self] in
                if self?.volumeRevision == revision { action() }
            }
        }
    }

    @MainActor public func start(onFailure: @escaping @MainActor @Sendable (String) -> Void) {
        generation += 1
        let current = generation
        queue.async { [self] in
            failure = { [weak self] message in
                if self?.generation == current { onFailure(message) }
            }
            if unavailable { fail("iPhone 未提供声音，画面和控制仍可使用。"); return }
            do {
                let output = try MirrorAudioPlayer()
                player = output
                decoder = try IOSStreamDecoder(output: output.format)
                errors = 0
            } catch { fail("无法启动手机声音，请检查 Mac 声音输出。") }
        }
    }

    @MainActor public func stop() {
        generation += 1
        volumeRevision += 1
        queue.async { [self] in reset() }
    }

    private func reset() {
        failure = nil
        gate = nil
        onAudible = nil
        decoder = nil
        player?.stop()
        player = nil
    }

    private func fail(_ message: String) {
        let notify = failure
        reset()
        if let notify { DispatchQueue.main.async { notify(message) } }
    }

    func offer(_ packet: Data) {
        if packet.isEmpty {
            queue.async { [self] in
                unavailable = true
                fail("iPhone 未提供声音，画面和控制仍可使用。")
            }
            return
        }
        guard slots.wait(timeout: .now()) == .success else { return }
        queue.async { [self] in
            defer { slots.signal() }
            guard let decoder, let player else { return }
            do {
                if let buffer = try decoder.decode(packet) {
                    try player.enqueue(buffer)
                    errors = 0
                    if gate?.ready(buffer, at: ProcessInfo.processInfo.systemUptime) == true, let notify = onAudible {
                        gate = nil
                        onAudible = nil
                        DispatchQueue.main.async { notify() }
                    }
                }
            } catch MirrorAudioError.output {
                fail("Mac 声音输出中断，请重新开启手机声音。")
            } catch {
                errors += 1
                if errors >= 20 { fail("无法解码 iPhone 声音，画面和控制仍可使用。") }
            }
        }
    }
}
