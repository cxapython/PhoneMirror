import AVFoundation
import XCTest
@testable import MirrorCore

final class IOSUSBIntegrationTests: XCTestCase {
    func testSelectedIPhoneProducesFrames() async throws {
        guard let serial = ProcessInfo.processInfo.environment["PHONEMIRROR_TEST_IOS_UDID"] else {
            throw XCTSkip("Set PHONEMIRROR_TEST_IOS_UDID to an unlocked, trusted USB iPhone to run hardware verification.")
        }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw XCTSkip("Video capture permission not granted to the test host.")
        }
        let sources = try await IOSMirrorSession.localSources()
        let device = try XCTUnwrap(sources.first { IOSMirrorSession.matches($0.serial, serial: serial) })
        let frames = expectation(description: "30 decoded frames from the selected USB source")
        let state = FrameState(done: frames)
        let session = try IOSMirrorSession.start(device: device) { state.receive($0) }
        await fulfillment(of: [frames], timeout: 20)
        await session.stopAndWait()
        XCTAssertNil(state.error)
        let dimensions = try XCTUnwrap(state.dimensions)
        XCTAssertGreaterThan(dimensions.0, 0)
        XCTAssertGreaterThan(dimensions.1, 0)
        print("USB verified: \(dimensions.0) × \(dimensions.1), 30 frames in \(state.elapsed) seconds")
    }

    @MainActor func testUSBFramesSurviveHIDAttempt() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["PHONEMIRROR_TEST_HID"] == "1", let serial = env["PHONEMIRROR_TEST_IOS_UDID"],
              AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            throw XCTSkip("Set PHONEMIRROR_TEST_HID=1 and PHONEMIRROR_TEST_IOS_UDID to test the handshake without sending touches.")
        }
        let sources = try await IOSMirrorSession.localSources()
        let device = try XCTUnwrap(sources.first { IOSMirrorSession.matches($0.serial, serial: serial) })
        let first = expectation(description: "USB before HID")
        let later = XCTestExpectation(description: "USB after HID")
        let initial = FrameState(done: first), subsequent = FrameState(done: later)
        let ready = DispatchSemaphore(value: 0)
        let session = try IOSMirrorSession.start(device: device) { event in
            initial.receive(event)
            if ready.wait(timeout: .now()) == .success {
                subsequent.receive(event)
                ready.signal()
            }
        }
        await fulfillment(of: [first], timeout: 20)
        guard initial.dimensions != nil else {
            await session.stopAndWait()
            XCTFail(initial.error ?? "No initial frames")
            return
        }
        let controller = IOSHIDControl()
        var unavailable: Error?
        do {
            try await controller.connect(device: device) { XCTFail("HID disconnected") }
            await controller.disconnect()
        } catch { unavailable = error }
        ready.signal()
        await fulfillment(of: [later], timeout: 20)
        await session.stopAndWait()
        guard subsequent.dimensions != nil else {
            XCTFail(subsequent.error ?? "No subsequent frames")
            return
        }
        print("USB before/after HID: 30 + 30 frames")
        if let unavailable {
            print("HID unavailable: \(unavailable.localizedDescription)")
            if env["PHONEMIRROR_REQUIRE_HID"] == "1" { throw unavailable }
        } else { print("HID connected and disconnected without touch input") }
    }

    func testOtherLocalTools() async throws {
        guard let serial = ProcessInfo.processInfo.environment["PHONEMIRROR_TEST_IOS_UDID"] else {
            throw XCTSkip("Set PHONEMIRROR_TEST_IOS_UDID to verify iPhone tools.")
        }
        let scanner = DeviceScanner()
        let report = await scanner.scan()
        let device = try XCTUnwrap(report.devices.first { $0.platform == .ios && $0.serial == serial && $0.connection == .connected })
        let apps = try await scanner.iosApps(on: device)
        XCTAssertFalse(apps.isEmpty)
        let logs = try await scanner.readIOSLogs(of: device, level: .verbose)
        XCTAssertFalse(logs.lines.isEmpty)
        let png = try await scanner.captureScreenshot(of: device)
        XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4e, 0x47])
        print("USB verified: \(apps.count) applications, \(logs.lines.count) log lines, PNG \(png.count) bytes")
    }

    private final class FrameState: @unchecked Sendable {
        private let done: XCTestExpectation
        private var first: Date?
        private var count = 0
        private(set) var elapsed = 0.0
        private(set) var dimensions: (Int, Int)?
        private(set) var error: String?

        init(done: XCTestExpectation) { self.done = done }

        // Only the capture callback mutates state, and only before fulfilling the expectation.
        func receive(_ event: IOSMirrorSession.Event) {
            guard count < 30, error == nil else { return }
            switch event {
            case let .frame(_, width, height):
                let now = Date()
                if first == nil { first = now }
                count += 1
                if count == 30 {
                    dimensions = (width, height)
                    elapsed = now.timeIntervalSince(first ?? now)
                    done.fulfill()
                }
            case let .ended(error):
                self.error = error
                done.fulfill()
            }
        }
    }
}
