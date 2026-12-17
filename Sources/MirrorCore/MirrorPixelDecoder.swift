import CoreMedia
import Foundation
import VideoToolbox

/// Decode once on the stream queue. Local display, snapshots and recording share those pixels.
final class MirrorPixelDecoder {
    private var session: VTDecompressionSession?
    private var format: CMFormatDescription?
    private var lastImage = -1.0

    deinit { if let session { VTDecompressionSessionInvalidate(session) } }

    func decode(_ sample: CMSampleBuffer, keyFrame: Bool, minimumInterval: TimeInterval = 0) throws -> CVPixelBuffer? {
        guard let description = CMSampleBufferGetFormatDescription(sample) else { throw MirrorError.decode }
        if format.map({ CMFormatDescriptionEqual($0, otherFormatDescription: description) }) != true {
            guard keyFrame else { return nil }
            if let session { VTDecompressionSessionInvalidate(session) }
            session = nil
            let status = VTDecompressionSessionCreate(allocator: nil, formatDescription: description,
                decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
            guard status == noErr else { throw MirrorError.decode }
            format = description
            lastImage = -1
        }
        guard let session else { throw MirrorError.decode }
        let now = ProcessInfo.processInfo.systemUptime
        let render = now - lastImage >= minimumInterval
        var pixels: CVPixelBuffer?
        // No asynchronous/temporal flags: the output handler completes during the call.
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample,
            flags: render ? [] : [._DoNotOutputFrame], infoFlagsOut: nil) { status, _, buffer, _, _ in
                if status == noErr { pixels = buffer }
            }
        guard status == noErr else { throw MirrorError.decode }
        guard let pixels else { return nil }
        lastImage = now
        return pixels
    }

    func displayFrame(_ sample: CMSampleBuffer, keyFrame: Bool) throws -> CMSampleBuffer? {
        guard let pixels = try decode(sample, keyFrame: keyFrame) else { return nil }
        return try Self.displaySample(pixels, time: sample.presentationTimeStamp)
    }

    static func displaySample(_ pixels: CVPixelBuffer, time: CMTime) throws -> CMSampleBuffer {
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels,
            formatDescriptionOut: &description) == noErr, let description else { throw MirrorError.decode }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time,
                                        decodeTimeStamp: .invalid)
        var frame: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels,
            formatDescription: description, sampleTiming: &timing, sampleBufferOut: &frame) == noErr,
            let frame else { throw MirrorError.decode }
        frame.markForImmediateDisplay()
        return frame
    }
}

extension CMSampleBuffer {
    func markForImmediateDisplay() {
        guard let array = CMSampleBufferGetSampleAttachmentsArray(self, createIfNecessary: true),
              CFArrayGetCount(array) > 0 else { return }
        let first = unsafeBitCast(CFArrayGetValueAtIndex(array, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
}
