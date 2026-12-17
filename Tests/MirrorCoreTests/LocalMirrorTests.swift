import AVFoundation
import CoreImage
import XCTest
@testable import MirrorCore

final class LocalMirrorTests: XCTestCase {
    func testMirrorSourceIdentifiers() {
        XCTAssertTrue(IOSMirrorSession.isPhoneID("00008020-000A1234567890BC"))
        XCTAssertTrue(IOSMirrorSession.isPhoneID(String(repeating: "b3", count: 20)))
        XCTAssertFalse(IOSMirrorSession.isPhoneID("FaceTime HD Camera"))
        XCTAssertFalse(IOSMirrorSession.isPhoneID("00008020-000A1234567890BC-Camera"))
    }

    func testQualityProfiles() {
        XCTAssertEqual(MirrorQuality.balanced.options, ["video_codec=h264", "max_size=1280", "max_fps=24", "video_bit_rate=4000000"])
        XCTAssertTrue(MirrorQuality.high.options.contains("max_size=1920"))
        XCTAssertTrue(MirrorQuality.smooth.options.contains("max_fps=60"))
        XCTAssertTrue(MirrorQuality.economy.options.contains("max_size=800"))
    }

    @MainActor
    func testDistinctMirrorsAndImmediateReopen() async throws {
        let scanner = DeviceScanner(overrides: .init(adb: "/usr/bin/false"))
        let devices = DeviceScanner.androidDevices("one device\ntwo device\n")
        let a = try scanner.startAndroidMirror(of: devices[0]) { _ in }
        XCTAssertThrowsError(try scanner.startAndroidMirror(of: devices[0]) { _ in })
        let b = try scanner.startAndroidMirror(of: devices[1]) { _ in }
        XCTAssertFalse(a.paste("no control"))
        a.stop()
        let reopened = try scanner.startAndroidMirror(of: devices[0]) { _ in }
        XCTAssertFalse(b.paste("disabled"))
        XCTAssertFalse(reopened.paste("disabled"))
        let done = expectation(description: "release all sessions")
        XCTAssertTrue(AndroidMirrorSession.finishBeforeQuit { done.fulfill() })
        await fulfillment(of: [done], timeout: 4)
    }

    @MainActor
    func testIndependentAndroidAppWindowsShareDeviceButNotPackage() async throws {
        let scanner = DeviceScanner(overrides: .init(adb: "/usr/bin/false"))
        let device = try XCTUnwrap(DeviceScanner.androidDevices("one device\n").first)
        let screen = try scanner.startAndroidMirror(of: device) { _ in }
        let first = try scanner.startAndroidMirror(of: device, app: "com.example.first") { _ in }
        let second = try scanner.startAndroidMirror(of: device, app: "com.example.second") { _ in }
        XCTAssertThrowsError(try scanner.startAndroidMirror(of: device, app: "com.example.first") { _ in })
        XCTAssertThrowsError(try scanner.startAndroidMirror(of: device, app: String(repeating: "a", count: 256)) { _ in })
        first.stop()
        XCTAssertNoThrow(try scanner.startAndroidMirror(of: device, app: "com.example.first") { _ in })
        XCTAssertFalse(screen.paste("disabled"))
        XCTAssertFalse(second.paste("disabled"))
        let done = expectation(description: "release main display and app windows")
        XCTAssertTrue(AndroidMirrorSession.finishBeforeQuit { done.fulfill() })
        await fulfillment(of: [done], timeout: 4)
    }

    func testMovieRotationAndCancelPreserveDestination() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("movie.mov")
        func frame(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
            var pixels: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &pixels)
            let result = try XCTUnwrap(pixels)
            CIContext().render(CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: width, height: height)), to: result)
            return result
        }
        let first = try frame(320, 640)
        let rotated = try frame(640, 320)
        let previous = Data("original".utf8)
        try previous.write(to: url)
        let empty = try MirrorMovie(destination: url, first: first)
        await empty.cancel()
        XCTAssertEqual(try Data(contentsOf: url), previous)
        let movie = try MirrorMovie(destination: url, first: first)
        try await movie.append(first, elapsed: 0)
        try await movie.append(rotated, elapsed: 0.25)
        try await movie.finish(elapsed: 0.5)
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let size = try await tracks.first?.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 320, height: 640))
        let duration = try await asset.load(.duration)
        XCTAssertEqual(duration.seconds, 0.5, accuracy: 0.04)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        XCTAssertNotNil(output.copyNextSampleBuffer()?.imageBuffer)
        let second = try XCTUnwrap(output.copyNextSampleBuffer()?.imageBuffer)
        CVPixelBufferLockBaseAddress(second, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(second, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(second)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(second)
        XCTAssertLessThan(base[10 * stride + 160 * 4 + 2], 20, "letterbox")
        XCTAssertGreaterThan(base[320 * stride + 160 * 4 + 2], 200, "center stays red")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["movie.mov"])
    }

    @MainActor
    func testUSBAndroidFirstFrame() async throws {
        guard let serial = ProcessInfo.processInfo.environment["PHONEMIRROR_TEST_ANDROID_SERIAL"] else {
            throw XCTSkip("Specify an authorized Android device to test video only.")
        }
        let scanner = DeviceScanner()
        let report = await scanner.scan()
        let phone = try XCTUnwrap(report.devices.first { $0.serial == serial && $0.platform == .android && $0.connection == .connected })
        let received = expectation(description: "first key frame")
        var finished = false
        let hevc = ProcessInfo.processInfo.environment["PHONEMIRROR_TEST_ANDROID_HEVC"] == "1"
        let session = try scanner.startAndroidMirror(of: phone, quality: hevc ? .ultra : .balanced,
                                                     codec: hevc ? .h265 : .h264) { event in
            guard !finished else { return }
            switch event {
            case .frame(let sample, let size, true):
                XCTAssertTrue(sample.isValid)
                XCTAssertNotNil(sample.imageBuffer, "Video frame is not available for recording")
                print("Local Android video: \(size.width) × \(size.height)")
            case .ended(let error): XCTFail(error)
            default: return
            }
            finished = true
            received.fulfill()
        }
        await fulfillment(of: [received], timeout: 25)
        session.stop()
        let closed = expectation(description: "release ADB")
        if !AndroidMirrorSession.finishBeforeQuit({ closed.fulfill() }) { closed.fulfill() }
        await fulfillment(of: [closed], timeout: 8)
    }
}
