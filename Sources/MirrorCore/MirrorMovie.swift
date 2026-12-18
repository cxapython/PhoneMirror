import AVFoundation
import CoreImage
import Foundation

/// A fixed-canvas movie with optional phone audio. The caller awaits each append, never queuing unbounded frames.
public actor MirrorMovie {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let audio: MirrorMovieAudio?
    private let audioInput: AVAssetWriterInput?
    private var nextAudio: Int64 = 0
    public nonisolated let start: TimeInterval
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let canvas: CGRect
    private let destination: URL
    private let staging: URL
    private var last: CMTime = .invalid

    public init(destination: URL, first: CVPixelBuffer, mbps: Int = 0, audio: MirrorMovieAudio? = nil) throws {
        self.destination = destination
        let temp = destination.deletingLastPathComponent().appendingPathComponent(".phone-\(UUID()).mov")
        staging = temp
        let width = CVPixelBufferGetWidth(first) & ~1
        let height = CVPixelBufferGetHeight(first) & ~1
        guard width > 0, height > 0 else { throw CommandError.failed("画面尺寸无效。") }
        canvas = CGRect(x: 0, y: 0, width: width, height: height)
        writer = try AVAssetWriter(outputURL: temp, fileType: .mov)
        var output: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height
        ]
        if (1...80).contains(mbps) { output[AVVideoCompressionPropertiesKey] = [AVVideoAverageBitRateKey: mbps * 1_000_000] }
        input = AVAssetWriterInput(mediaType: .video, outputSettings: output)
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ])
        guard writer.canAdd(input) else { throw CommandError.failed("Mac 不支持当前画面的 H.264 编码。") }
        writer.add(input)
        self.audio = audio
        if audio != nil {
            let track = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 2,
                AVSampleRateKey: Int(MirrorMovieAudio.rate), AVEncoderBitRateKey: 160_000
            ])
            track.expectsMediaDataInRealTime = true
            guard writer.canAdd(track) else { throw CommandError.failed("无法添加 AAC 录音轨道。") }
            writer.add(track)
            audioInput = track
        } else { audioInput = nil }
        start = ProcessInfo.processInfo.systemUptime
        guard writer.startWriting() else {
            try? FileManager.default.removeItem(at: temp)
            throw writer.error ?? CommandError.failed("无法开始录屏。")
        }
        writer.startSession(atSourceTime: .zero)
        audio?.begin()
    }

    private func appendAudio(stop: Bool = false) throws {
        guard let audio, let audioInput else { return }
        guard audioInput.isReadyForMoreMediaData || stop else { return }
        let chunk = audio.drain(stop: stop)
        guard !chunk.bytes.isEmpty, audioInput.isReadyForMoreMediaData else { return }
        let rate = MirrorMovieAudio.rate
        let frames = Int64(chunk.bytes.count / MirrorMovieAudio.bytesPerFrame)
        let first = Int64((chunk.end - start) * Double(rate)) - frames
        // Use sample counts for continuous playback; re-anchor after a real gap.
        if nextAudio == 0 || first - nextAudio > Int64(rate / 12) { nextAudio = max(0, first) }
        let buffer = try MirrorMovieAudio.sample(chunk.bytes, at: CMTime(value: nextAudio, timescale: rate))
        guard audioInput.append(buffer) else { throw writer.error ?? CommandError.failed("录屏声音写入失败。") }
        nextAudio += frames
    }

    public func append(_ pixels: CVPixelBuffer, elapsed: TimeInterval) throws {
        guard writer.status == .writing else { throw writer.error ?? CommandError.failed("录屏已停止。") }
        try appendAudio()
        guard input.isReadyForMoreMediaData else { return }
        let time = last.isValid ? CMTime(seconds: elapsed, preferredTimescale: 600) : .zero
        guard !last.isValid || time > last else { return }
        var output: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool,
              CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let output else {
            throw CommandError.failed("无法为录屏分配画面缓存。")
        }
        let image = CIImage(cvPixelBuffer: pixels)
        let scale = min(canvas.width / image.extent.width, canvas.height / image.extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let centered = scaled.transformed(by: CGAffineTransform(translationX: canvas.midX - scaled.extent.midX,
                                                                y: canvas.midY - scaled.extent.midY))
        context.render(centered.composited(over: CIImage(color: .black).cropped(to: canvas)), to: output)
        guard adaptor.append(output, withPresentationTime: time) else {
            throw writer.error ?? CommandError.failed("录屏写入失败。")
        }
        last = time
    }

    public func cancel() {
        _ = audio?.drain(stop: true)
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: staging)
    }

    public func finish(elapsed: TimeInterval) async throws {
        do { try appendAudio(stop: true) } catch { cancel(); throw error }
        guard writer.status == .writing else {
            let error = writer.error ?? CommandError.failed("录屏已停止。")
            if writer.status == .failed { cancel() }
            throw error
        }
        guard last.isValid else { cancel(); throw CommandError.failed("未收到可录制画面。") }
        writer.endSession(atSourceTime: max(last + CMTime(value: 1, timescale: 30), CMTime(seconds: elapsed, preferredTimescale: 600)))
        input.markAsFinished()
        audioInput?.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            cancel()
            throw writer.error ?? CommandError.failed("录屏保存失败。")
        }
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: destination)
            }
        } catch {
            throw CommandError.failed("无法移到目标位置。录屏保留在：\(staging.path)")
        }
    }
}
