import AVFoundation
import CoreMedia
import CoreVideo
import Darwin
import XCTest
@testable import MirrorCore

final class IOSFeaturesTests: XCTestCase {
    func testUSBProgressDistinguishesQuietVideoFromStoppedCapture() {
        var progress = IOSUSBProgress()
        progress.begin(at: 0)
        progress.frame(at: 1)
        progress.audio(at: 6)
        XCTAssertEqual(progress.check(at: 7), .wait)
        XCTAssertEqual(progress.check(at: 11), .reconnect)
        progress.begin(at: 12)
        progress.frame(at: 13)
        progress.audio(at: 28)
        XCTAssertEqual(progress.check(at: 28), .reconnect)
        progress.begin(at: 30)
        progress.audio(at: 38)
        XCTAssertEqual(progress.check(at: 38), .failed)
    }

    func testUSBProgressRegainsRetryBudgetOnlyAfterStablePlayback() {
        var progress = IOSUSBProgress()
        for start in [0.0, 10.0] {
            progress.begin(at: start)
            XCTAssertEqual(progress.check(at: start + 7), .wait)
            XCTAssertEqual(progress.check(at: start + 8), .reconnect)
        }
        progress.begin(at: 20)
        for t in 21...51 { progress.frame(at: Double(t)) }
        XCTAssertEqual(progress.check(at: 55), .wait)
        XCTAssertEqual(progress.check(at: 56), .reconnect)
    }

    func testDiscoveryRequiresCompleteIdentityAndPreservesRepeatedTags() throws {
        func field(_ value: String) -> Data { Data([UInt8(value.utf8.count)]) + Data(value.utf8) }
        let id = field("Identifier=phone"), first = field("authTag=first==")
        let txt = id + first + field("other=3") + field("AUTHTAG=second")
        let ad = try XCTUnwrap(IOSAdvertisement(txt))
        XCTAssertEqual(ad.identifier, "phone")
        XCTAssertEqual(ad.tags, ["first==", "second"])
        for bad in [id, first, id + field("authTag="), txt + Data([3, 65]), field("identifier=\0") + first] {
            XCTAssertNil(IOSAdvertisement(bad))
        }
    }

    func testNumericEndpointsPreservePortAndIPv6Scope() {
        var v4 = sockaddr_in()
        v4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        v4.sin_family = sa_family_t(AF_INET); v4.sin_port = UInt16(4321).bigEndian
        inet_pton(AF_INET, "192.0.2.1", &v4.sin_addr)
        XCTAssertEqual(IOSAdvertisement.endpoint(withUnsafeBytes(of: &v4) { Data($0) }), "192.0.2.1:4321")
        var v6 = sockaddr_in6()
        v6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        v6.sin6_family = sa_family_t(AF_INET6); v6.sin6_port = UInt16(1234).bigEndian
        inet_pton(AF_INET6, "fe80::1", &v6.sin6_addr); v6.sin6_scope_id = 1
        XCTAssertEqual(IOSAdvertisement.endpoint(withUnsafeBytes(of: &v6) { Data($0) }), "[fe80::1%1]:1234")
        XCTAssertNil(IOSAdvertisement.endpoint(Data([0, UInt8(AF_INET)])))
    }

    func testVideoSettingsRoundTripAndBounds() throws {
        var settings = IOSVideoSettings()
        settings.longEdge = 960; settings.fps = 60; settings.mbps = 80
        XCTAssertEqual(try JSONDecoder().decode(IOSVideoSettings.self, from: JSONEncoder().encode(settings)), settings)
        XCTAssertEqual(settings.dimensions(1216, 2656).0, 438)
        XCTAssertEqual(settings.dimensions(2656, 1216).0, 960)
        XCTAssertEqual(settings.dimensions(400, 720).1, 720)
        XCTAssertEqual(settings.frameRate, 60); XCTAssertEqual(settings.bitrate, 80)
        settings.fps = 61; settings.mbps = -1; settings.longEdge = 1
        XCTAssertEqual(settings.frameRate, 0); XCTAssertEqual(settings.bitrate, 0)
        XCTAssertEqual(settings.dimensions(1216, 2656).1, 2656)
    }

    func testVideoLimitDoesNotDelayRotation() throws {
        func sample(_ width: Int, _ height: Int) throws -> CMSampleBuffer {
            var pixels: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixels), kCVReturnSuccess)
            return try MirrorPixelDecoder.displaySample(XCTUnwrap(pixels), time: .zero)
        }
        var settings = IOSVideoSettings(); settings.fps = 15; settings.longEdge = 320
        let filter = IOSVideoFilter(settings), portrait = try sample(360, 640)
        let a = try XCTUnwrap(filter.process(portrait, time: 1)?.imageBuffer)
        XCTAssertEqual(CVPixelBufferGetWidth(a), 180); XCTAssertEqual(CVPixelBufferGetHeight(a), 320)
        XCTAssertNil(try filter.process(portrait, time: 1.01))
        XCTAssertNotNil(try filter.process(portrait, time: 1.08))
        let b = try XCTUnwrap(filter.process(sample(640, 360), time: 1.09)?.imageBuffer)
        XCTAssertEqual(CVPixelBufferGetWidth(b), 320); XCTAssertEqual(CVPixelBufferGetHeight(b), 180)
    }

    func testPhysicalPanelRotationMatchesDigitizerAndBypassesFrameLimit() throws {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 128, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let raw = try XCTUnwrap(buffer)
        // Left half white, right half black: rotating in opposite directions must swap top/bottom.
        CVPixelBufferLockBaseAddress(raw, [])
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(raw))
        for y in 0..<128 {
            let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(raw)).assumingMemoryBound(to: UInt32.self)
            for x in 0..<64 { row[x] = x < 32 ? 0xffffffff : 0xff000000 }
        }
        CVPixelBufferUnlockBaseAddress(raw, [])
        let sample = try MirrorPixelDecoder.displaySample(raw, time: .zero)
        var settings = IOSVideoSettings(); settings.fps = 1
        let filter = IOSVideoFilter(settings)
        for (time, direction) in [IOSHIDOrientation.portRight, .portLeft].enumerated() {
            filter.setPanelOrientation(direction)
            let frame = try XCTUnwrap(filter.process(sample, time: Double(time) / 100))
            let output = try XCTUnwrap(frame.imageBuffer)
            XCTAssertEqual(CVPixelBufferGetWidth(output), 128)
            XCTAssertEqual(CVPixelBufferGetHeight(output), 64)
            CVPixelBufferLockBaseAddress(output, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
            let pixels = try XCTUnwrap(CVPixelBufferGetBaseAddress(output))
            for y in [8, 56] {
                let point = direction.digitizerPoint(CGPoint(x: 0.5, y: CGFloat(y) / 64))
                let blue = pixels.load(fromByteOffset: y * CVPixelBufferGetBytesPerRow(output) + 64 * 4, as: UInt8.self)
                XCTAssertEqual(blue > 127, point.x < 0.5)
            }
            if direction == .portLeft { XCTAssertTrue(try filter.process(frame, time: 2) === frame) }
        }
        filter.setPanelOrientation(.portrait)
        XCTAssertTrue(try filter.process(sample, time: 2.01) === sample)
    }

    func testWiFiVolumeGateWaitsForSoundAfterSettlingAndFiresOnce() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480))
        buffer.frameLength = 480
        for c in 0..<2 { for i in 0..<480 { buffer.floatChannelData![c][i] = 0 } }
        var gate = IOSVolumeGate(started: 10)
        buffer.floatChannelData![1][34] = -0.1
        for i in 0..<10 { XCTAssertFalse(gate.ready(buffer, at: 12.9 + Double(i) * 0.009)) }
        for i in 0..<4 { XCTAssertFalse(gate.ready(buffer, at: 13 + Double(i) * 0.01)) }
        buffer.floatChannelData![1][34] = 0
        for i in 0..<20 { XCTAssertFalse(gate.ready(buffer, at: 14 + Double(i) * 0.01)) }
        buffer.floatChannelData![0][12] = 0.1
        for i in 0..<15 { XCTAssertEqual(gate.ready(buffer, at: 15 + Double(i) * 0.01), i == 4) }
    }

    func testCoreDeviceAudioDecodesStereoELDPackets() throws {
        let pcm = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        var desc = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatMPEG4AAC_ELD,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 480, mBytesPerFrame: 0,
            mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        let eld = try XCTUnwrap(AVAudioFormat(streamDescription: &desc))
        let encoder = try XCTUnwrap(AVAudioConverter(from: pcm, to: eld))
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 480))
        input.frameLength = 480
        for channel in 0..<2 {
            for i in 0..<480 { input.floatChannelData![channel][i] = sin(Float(i) * .pi / 24) * 0.1 }
        }
        let decoder = try IOSStreamDecoder(output: pcm)
        XCTAssertThrowsError(try decoder.decode(Data()))
        XCTAssertThrowsError(try decoder.decode(Data(count: 4097)))
        for _ in 0..<4 {
            let compressed = AVAudioCompressedBuffer(format: eld, packetCapacity: 1, maximumPacketSize: 4096)
            let result = encoder.convert(to: compressed, error: nil) { _, status in
                status.pointee = .haveData
                return input
            }
            XCTAssertEqual(result, .haveData)
            let packet = Data(bytes: compressed.data, count: Int(compressed.byteLength))
            let decoded = try XCTUnwrap(decoder.decode(packet))
            XCTAssertEqual(decoded.frameLength, 480)
            for channel in 0..<2 {
                let samples = UnsafeBufferPointer(start: decoded.floatChannelData![channel], count: 480)
                XCTAssertGreaterThan(samples.max() ?? 0, 0.05)
            }
        }
    }

    func testAudioAndVideoRecordsRemainSeparate() throws {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: Data([128,0,0,3,4,5,6, 0,0,0,2,1,2, 128,0,0,0]))
        try pipe.fileHandleForWriting.close()
        let packet = expectation(description: "audio packet")
        let key = expectation(description: "damaged video requests a keyframe")
        let unavailable = expectation(description: "no audio")
        let end = expectation(description: "EOF")
        IOSVideoReader.run(pipe.fileHandleForReading, requestKeyframe: { key.fulfill() }, audio: { bytes in
            if bytes.isEmpty { unavailable.fulfill() }
            else { XCTAssertEqual(bytes, Data([4,5,6])); packet.fulfill() }
        }) { event in
            guard case .ended(let message) = event, !message.contains("HEVC") else { return XCTFail() }
            end.fulfill()
        }
        wait(for: [packet, key, unavailable, end], timeout: 1, enforceOrder: true)
    }

    func testVideoReaderRejectsBadLengthsAndIncompleteFrames() throws {
        let pipe = Pipe(), handle = pipe.fileHandleForReading
        try pipe.fileHandleForWriting.write(contentsOf: Data([1, 2, 3]))
        try pipe.fileHandleForWriting.close()
        XCTAssertThrowsError(try IOSVideoReader.read(handle, count: 0))
        XCTAssertThrowsError(try IOSVideoReader.read(handle, count: (16 << 20) + 1))
        XCTAssertEqual(try IOSVideoReader.read(handle, count: 2), Data([1, 2]))
        XCTAssertThrowsError(try IOSVideoReader.read(handle, count: 2))
    }

    func testVideoReaderSkipsDamagedPicturesButStopsOnBrokenFraming() throws {
        let pipe = Pipe()
        let damaged = Data([0, 0, 0, 2, 1, 2])
        try pipe.fileHandleForWriting.write(contentsOf: damaged + damaged + Data([0, 0, 0, 0]))
        try pipe.fileHandleForWriting.close()
        let key = expectation(description: "only one recovery request")
        let end = expectation(description: "invalid size ends the stream")
        IOSVideoReader.run(pipe.fileHandleForReading, requestKeyframe: { key.fulfill() }) { event in
            guard case .ended(let message) = event, message.contains("HEVC") else { return XCTFail() }
            end.fulfill()
        }
        wait(for: [key, end], timeout: 1, enforceOrder: true)
    }

    func testSystemPanelsUseOppositeSidesOfTopEdge() throws {
        for control in [true, false] {
            let steps = MirrorGesture.systemPanel(controlCenter: control).steps
            let start = try XCTUnwrap(steps.first?.points.first), end = try XCTUnwrap(steps.last?.points.first)
            XCTAssertEqual(start.y, 0); XCTAssertEqual(start.x > 0.5, control)
            XCTAssertEqual(start.x, end.x); XCTAssertTrue((0...1).contains(start.x))
            XCTAssertTrue((0.5...1).contains(end.y)); XCTAssertGreaterThan(steps.last?.milliseconds ?? 0, 0)
        }
    }
}
