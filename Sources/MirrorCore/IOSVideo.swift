import CoreImage
import CoreMedia
import Foundation

public struct IOSVideoSettings: Codable, Equatable, Sendable {
    public var longEdge = 0
    public var fps = 0
    public var mbps = 0
    public init() {}
    public var bitrate: Int { (1...80).contains(mbps) ? mbps : 0 }
    public var frameRate: Int { (1...60).contains(fps) ? fps : 0 }
    func dimensions(_ width: Int, _ height: Int) -> (Int, Int) {
        guard (320...3840).contains(longEdge), max(width, height) > longEdge else { return (width, height) }
        func scaled(_ value: Int) -> Int { max(2, (value * longEdge / max(width, height)) & ~1) }
        return (scaled(width), scaled(height))
    }
}

/// One filter per serial capture/decode queue. Drop frames only after decoding.
public final class IOSVideoFilter: @unchecked Sendable {
    private let settings: IOSVideoSettings
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private var last: TimeInterval = -1
    private var previous = CGSize.zero
    private var previousRotation = IOSHIDOrientation.portrait
    private let rotationLock = NSLock()
    private var rotation = IOSHIDOrientation.portrait
    public init(_ settings: IOSVideoSettings) { self.settings = settings }

    /// CoreDevice may encode the physical panel in portrait even for landscape apps.
    /// Orientation events arrive on the main actor, not the video decode queue.
    public func setPanelOrientation(_ orientation: IOSHIDOrientation) {
        rotationLock.withLock { rotation = orientation }
    }

    public func process(_ sample: CMSampleBuffer, time: TimeInterval = ProcessInfo.processInfo.systemUptime) throws -> CMSampleBuffer? {
        guard let input = sample.imageBuffer else { throw MirrorError.decode }
        let rawWidth = CVPixelBufferGetWidth(input), rawHeight = CVPixelBufferGetHeight(input)
        let direction = rawWidth < rawHeight ? rotationLock.withLock { rotation } : .portrait
        let (w, h) = direction == .portrait ? (rawWidth, rawHeight) : (rawHeight, rawWidth)
        let size = CGSize(width: w, height: h)
        let fps = settings.frameRate
        if previous == size && previousRotation == direction && fps > 0 && time - last < 1 / Double(fps) - 0.001 { return nil }
        last = time; previous = size; previousRotation = direction
        let (width, height) = settings.dimensions(w, h)
        guard direction != .portrait || width != w || height != h else { return sample }
        var dest: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String:Any]] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs, &dest) == kCVReturnSuccess, let dest else { throw MirrorError.decode }
        let filter = CGAffineTransform(scaleX: CGFloat(width) / CGFloat(w), y: CGFloat(height) / CGFloat(h))
        var image = CIImage(cvPixelBuffer: input)
        if direction != .portrait { image = image.oriented(direction == .portRight ? .left : .right) }
        context.render(image.transformed(by: filter), to: dest)
        return try MirrorPixelDecoder.displaySample(dest, time: sample.presentationTimeStamp)
    }
}

enum IOSVideoReader {
    static func read(_ handle: FileHandle, count: Int) throws -> Data {
        guard (1...(16 << 20)).contains(count) else { throw MirrorError.decode }
        var buffer = Data()
        while buffer.count < count {
            guard let part = try handle.read(upToCount: count - buffer.count), !part.isEmpty else { throw MirrorError.connection }
            buffer.append(part)
        }
        return buffer
    }
    static func run(_ file: FileHandle, requestKeyframe: @escaping @Sendable () -> Void,
                    audio: @escaping @Sendable (Data) -> Void = { _ in },
                    deliver: @escaping @Sendable (IOSMirrorSession.Event) -> Void) {
        defer { try? file.close() }
        var decoder = MirrorPixelDecoder()
        var stream = MirrorAnnexB(codec: .h265)
        var lastDecoded = ProcessInfo.processInfo.systemUptime
        var recoveringSince: TimeInterval?
        do {
            while true {
                try autoreleasepool {
                    // Only a fully read, length-delimited frame is safe to skip.
                    let header = try read(file, count: 4)
                    let size = header.reduce(0) { ($0 << 8) | Int($1) }
                    if size & 0x8000_0000 != 0 {
                        let length = size & 0x7fff_ffff
                        guard length <= 4096 else { throw MirrorError.decode }
                        audio(length == 0 ? Data() : try read(file, count: length))
                        return
                    }
                    let bytes = try read(file, count: size)
                    let now = ProcessInfo.processInfo.systemUptime
                    do {
                        let pts = Int64(now * 1_000_000)
                        if let sample = try stream.sample(bytes, presentationTime: pts, config: false, key: false) {
                            let flags = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
                            let key = flags?.first?[kCMSampleAttachmentKey_NotSync as String] as? Bool != true
                            if let frame = try decoder.displayFrame(sample, keyFrame: key), let image = frame.imageBuffer {
                                lastDecoded = now
                                recoveringSince = nil
                                deliver(.frame(frame, width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image)))
                                return
                            }
                        }
                        // VideoToolbox may drop frames without throwing. Recover only
                        // when new data arrives, not while a static display is silent.
                        if now - lastDecoded < 1 { return }
                    } catch { /* A damaged access unit can be skipped. */ }
                    if recoveringSince == nil {
                        // Keep VPS/SPS/PPS. A fresh decoder waits for random access.
                        decoder = MirrorPixelDecoder()
                        recoveringSince = now
                        requestKeyframe()
                    }
                    if let recoveringSince, now - recoveringSince >= 10 { throw MirrorError.decode }
                }
            }
        } catch MirrorError.decode {
            deliver(.ended("Mac 无法解码 iPhone 的 HEVC 画面，请重试。"))
        } catch {
            deliver(.ended("iPhone 屏幕连接已断开，请检查设备和网络。"))
        }
    }
}
