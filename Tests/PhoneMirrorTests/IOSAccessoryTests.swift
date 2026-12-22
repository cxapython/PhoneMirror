import AppKit
import CoreMedia
import XCTest
@testable import MirrorCore
@testable import PhoneMirror

final class IOSAccessoryTests: XCTestCase {
    private func sink() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let tool = folder.appendingPathComponent("capture")
        try "#!/bin/sh\necho READY\nexec /bin/cat > \"$0.frames\"\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        return tool
    }

    @MainActor func testAutomaticHIDAndWDAVisibility() async throws {
        let model = IOSMirrorModel(pendingRelease: nil)
        func device(_ version: String?) -> Device {
            Device(platform: .ios, serial: "fixture", name: "fixture", model: nil,
                   systemVersion: version, connection: .offline, hint: nil)
        }
        for (version, wireless, wda) in [("26.7", false, true), ("27.0", false, false),
                                         ("26.7", true, false), (nil, false, false)] {
            model.start(device(version), wireless: wireless)
            XCTAssertEqual(model.showsWDA, wda)
            XCTAssertEqual(model.useHID, !wda)
            XCTAssertFalse(model.controlEnabled)
            await model.stop()?.value
        }
        model.updateFrameSize(CGSize(width: 200, height: 400))
        model.connectWDA(for: device(nil), scanner: DeviceScanner())
        XCTAssertFalse(model.controlBusy)
        model.setControl(true, for: device(nil), scanner: DeviceScanner())
        for _ in 0..<50 where model.controlBusy { await Task.yield() }
        XCTAssertTrue(model.showsWDA)
        XCTAssertTrue(model.useHID)
        XCTAssertFalse(model.controlEnabled)
        XCTAssertNotNil(model.controlError)
        let controller = IOSHIDControl()
        let tool = try sink()
        try await controller.start(helper: tool, serial: "fixture") {}
        model.attachHID(controller)
        XCTAssertFalse(model.showsWDA)
        XCTAssertTrue(model.controlEnabled)
        await model.stop()?.value
    }

    @MainActor func testSharedStreamKeyboardDoesNotEnableMouseOrWDA() async throws {
        let tool = try sink(), hid = IOSHIDControl(), model = IOSMirrorModel(pendingRelease: nil)
        try await hid.start(helper: tool, serial: "fixture") {}
        model.attachStream(hid, filter: IOSVideoFilter(IOSVideoSettings()))
        model.updateFrameSize(CGSize(width: 200, height: 400))
        XCTAssertTrue(model.canType)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "a", charactersIgnoringModifiers: "a",
            isARepeat: false, keyCode: 0))
        XCTAssertFalse(model.handleKeyboard(key))
        model.toggleTyping()
        XCTAssertTrue(model.handleKeyboard(key))
        XCTAssertFalse(model.controlEnabled)
        XCTAssertFalse(model.showsWDA)
        hid.onEvent?(.keyboardError)
        XCTAssertFalse(model.typing)
        XCTAssertNotNil(model.controlError)
        await model.stop()?.value
        let bytes = try Data(contentsOf: URL(fileURLWithPath: tool.path + ".frames"))
        XCTAssertEqual(bytes, Data([0x30, 4]) + Data(count: 7) + Data([0x33]) + Data(count: 8))
    }

    @MainActor func testWiFiOutputPreferenceAndVolumeMessages() async throws {
        let phone = Device(platform: .ios, serial: UUID().uuidString, name: "fixture", model: nil,
                           systemVersion: "27", connection: .offline, hint: nil)
        let key = "ios.dualAudio." + phone.id.lowercased()
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let model = IOSMirrorModel(pendingRelease: nil)
        model.start(phone, wireless: true)
        XCTAssertTrue(model.macOnly)
        model.setMacOnly(false)
        await model.stop()?.value
        model.start(phone, wireless: true)
        XCTAssertFalse(model.macOnly)
        await model.stop()?.value
        let tool = try sink(), controller = IOSHIDControl()
        try await controller.start(helper: tool, serial: "fixture") {}
        model.attachStream(controller, filter: IOSVideoFilter(IOSVideoSettings()))
        controller.onEvent?(.volumeError)
        XCTAssertNotNil(model.audioError)
        XCTAssertFalse(model.controlEnabled)
        XCTAssertTrue(controller.setMacOnly(true))
        XCTAssertTrue(controller.setMacOnly(false))
        await model.stop()?.value
        XCTAssertFalse(controller.setMacOnly(true))
        let bytes = try Data(contentsOf: URL(fileURLWithPath: tool.path + ".frames"))
        XCTAssertEqual(bytes, Data([0x39, 1]) + Data(count: 7) + Data([0x39]) + Data(count: 8))
        XCTAssertEqual(IOSHIDEvent("VOLUME_ERROR"), .volumeError)
    }

    @MainActor func testSystemButtonsDoNotInjectModifierKeystrokes() async throws {
        let tool = try sink(), hid = IOSHIDControl(), model = IOSMirrorModel(pendingRelease: nil)
        try await hid.start(helper: tool, serial: "test") {}
        model.attachHID(hid)
        model.press(.home); model.press(.power); model.press(.softwareKeyboard)
        XCTAssertTrue(model.typing)
        await model.stop()?.value
        let bytes = try Data(contentsOf: URL(fileURLWithPath: tool.path + ".frames"))
        var expected = Data()
        for code: UInt8 in [3, 1, 2] { expected.append(Data([0x37, code]) + Data(count: 7)) }
        expected.append(Data([0x33]) + Data(count: 8))
        XCTAssertEqual(bytes, expected)
    }

    @MainActor func testOnlyLastPlayingWindowSendsOneWayPause() async throws {
        let first = IOSMirrorModel(pendingRelease: nil), last = IOSMirrorModel(pendingRelease: nil)
        let a = try sink(), b = try sink()
        for (model, tool) in [(first, a), (last, b)] {
            let hid = IOSHIDControl()
            try await hid.start(helper: tool, serial: "test") {}
            model.updateFrameSize(CGSize(width: 400, height: 800))
            model.attachHID(hid)
        }
        await first.stop()?.value
        await last.stop()?.value
        await last.stop()?.value
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: a.path + ".frames")), Data())
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: b.path + ".frames")),
                       Data([0x37, 4]) + Data(count: 7))
    }

    func testKeyReportsIncludeModifiersAndReleaseOverlappingKeys() {
        var keys = IOSKeyboard()
        XCTAssertEqual(keys.report(code: 0, type: .keyDown, flags: .shift), [4, 0xe1])
        XCTAssertNil(keys.report(code: 0, type: .keyDown, flags: .shift))
        XCTAssertEqual(keys.report(code: 56, type: .flagsChanged, flags: []), [4])
        XCTAssertEqual(keys.report(code: 13, type: .keyDown, flags: []), [4, 26])
        XCTAssertEqual(keys.report(code: 0, type: .keyUp, flags: []), [26])
        XCTAssertEqual(keys.report(code: 13, type: .keyUp, flags: []), [])
        XCTAssertEqual(keys.report(code: 123, type: .keyDown, flags: .control), [80, 0xe0])
        XCTAssertNil(keys.report(code: 0xffff, type: .keyDown, flags: []))
    }

    @MainActor func testPanelOrientationBeforeInputAndAfterDisablingControl() async throws {
        let tool = try sink(), hid = IOSHIDControl(), model = IOSMirrorModel(pendingRelease: nil)
        try await hid.start(helper: tool, serial: "fixture") {}
        let filter = IOSVideoFilter(IOSVideoSettings())
        model.attachStream(hid, filter: filter)
        let event = try XCTUnwrap(hid.onEvent)
        var pixels: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 128, 256, kCVPixelFormatType_32BGRA, nil, &pixels), kCVReturnSuccess)
        let panel = try MirrorPixelDecoder.displaySample(XCTUnwrap(pixels), time: .zero)
        func display() throws {
            let image = try XCTUnwrap(filter.process(panel)?.imageBuffer)
            model.updateFrameSize(CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image)))
        }
        event(.orientation(.portLeft))
        // A portrait frame already queued before the event must not erase the detected side.
        model.updateFrameSize(CGSize(width: 128, height: 256))
        try display()
        XCTAssertEqual(model.frameSize, CGSize(width: 256, height: 128))
        XCTAssertEqual(model.hidOrientation, .portLeft)
        XCTAssertFalse(model.controlEnabled)
        let device = Device(platform: .ios, serial: "fixture", name: "fixture", model: nil,
                            systemVersion: nil, connection: .connected, hint: nil)
        model.setControl(true, for: device, scanner: DeviceScanner())
        XCTAssertEqual(hid.orientation, .portLeft)
        event(.orientation(.portRight))
        XCTAssertEqual(hid.orientation, .portRight)
        model.setControl(false, for: device, scanner: DeviceScanner())
        event(.orientation(nil))
        try display()
        XCTAssertEqual(model.hidOrientation, .portRight)
        event(.orientation(.portrait))
        try display()
        XCTAssertEqual(model.hidOrientation, .portrait)
        XCTAssertEqual(model.frameSize, CGSize(width: 128, height: 256))
        await model.stop(ending: false)?.value
        event(.orientation(.portLeft))
        XCTAssertNil(model.detected)
    }

    @MainActor func testSameSizeHalfTurnLiftsOldTouchesAndRespectsOverride() async throws {
        let tool = try sink(), hid = IOSHIDControl(), model = IOSMirrorModel(pendingRelease: nil)
        try await hid.start(helper: tool, serial: "test") {}
        model.updateFrameSize(CGSize(width: 2000, height: 1000))
        model.attachHID(hid)
        let event = try XCTUnwrap(hid.onEvent)
        event(.orientation(.portRight))
        XCTAssertNotNil(model.beginPointer(.zero))
        event(.orientation(.portLeft))
        XCTAssertEqual(hid.orientation, .portLeft)
        XCTAssertNotNil(model.beginPointer(.zero))
        event(.orientation(nil))
        XCTAssertEqual(hid.orientation, .portLeft)
        model.landscapeMode = .right
        event(.orientation(.portLeft))
        XCTAssertEqual(hid.orientation, .portRight)
        model.landscapeMode = .automatic
        XCTAssertEqual(hid.orientation, .portLeft)
        model.updateFrameSize(CGSize(width: 1000, height: 2000))
        XCTAssertEqual(hid.orientation, .portrait)
        await model.stop(ending: false)?.value
        event(.orientation(.portLeft))
        XCTAssertNil(model.detected)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: tool.path + ".frames"))
        XCTAssertEqual(bytes, Data([1,255,255,0,0,0,0,0,0]) + Data(count: 9) +
                       Data([1,0,0,255,255,0,0,0,0]) + Data(count: 9))
    }

    @MainActor func testHalfTurnWhileMovingDoesNotReplayHeldGameKeys() async throws {
        let tool = try sink(), hid = IOSHIDControl(), model = IOSMirrorModel(pendingRelease: nil)
        try await hid.start(helper: tool, serial: "test") {}
        let size = CGSize(width: 2000, height: 1000)
        model.updateFrameSize(size)
        model.attachHID(hid)
        model.game.attachInput(hid, size: size)
        func key(_ code: UInt16, _ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                          windowNumber: 0, context: nil, characters: "",
                                          charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        }
        XCTAssertTrue(model.game.handle(try key(13, .keyDown))) // W: stick center and forward
        hid.onEvent?(.orientation(.portLeft))
        XCTAssertEqual(model.game.mode, .playing)
        XCTAssertTrue(model.game.handle(try key(49, .keyDown))) // Space: jump alone, no stick
        XCTAssertTrue(model.game.handle(try key(13, .keyUp)))
        XCTAssertTrue(model.game.handle(try key(49, .keyUp)))
        await hid.disconnect()
        let bytes = try Data(contentsOf: URL(fileURLWithPath: tool.path + ".frames"))
        XCTAssertEqual(bytes.count, 21 * 4 + 9)
        guard bytes.count == 93 else { return }
        XCTAssertEqual(bytes[0], 0x81)
        XCTAssertEqual(bytes[21], 0x81)
        XCTAssertEqual(bytes[42..<51], Data(count: 9))
        XCTAssertEqual(bytes[51], 0x81)
        XCTAssertEqual(bytes[72], 0x80)
    }

    @MainActor func testPasteNeedsAckAndFocusAndBrightnessNeedsConfirmation() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let tool = try sink(), hid = IOSHIDControl(), model = IOSMirrorModel(pendingRelease: nil, board: board)
        try await hid.start(helper: tool, serial: "test") {}
        model.attachHID(hid)
        let event = try XCTUnwrap(hid.onEvent)
        let text = "测试 🍎\nabc"
        board.setString(text, forType: .string)
        model.clipboard.paste()
        model.clipboard.paste() // cannot overwrite an outstanding request
        model.endTyping() // window lost focus
        event(.clipboardReady)
        model.clipboard.paste()
        event(.clipboardError)
        XCTAssertNotNil(model.controlError)
        model.clipboard.paste()
        event(.clipboardReady)
        event(.clipboardReady) // a duplicate ack must not paste twice
        XCTAssertFalse(model.copying)
        XCTAssertFalse(hid.writeClipboard(String(repeating: "中", count: 2800)))
        XCTAssertFalse(hid.writeClipboard(""))
        model.toggleBrightness()
        model.toggleBrightness()
        XCTAssertTrue(model.changingBrightness)
        XCTAssertFalse(model.dimmed)
        event(.dimmed(true))
        XCTAssertTrue(model.dimmed)
        model.toggleBrightness()
        event(.brightnessError)
        XCTAssertTrue(model.dimmed)
        XCTAssertFalse(model.changingBrightness)
        await model.stop()?.value
        let bytes = try Data(contentsOf: URL(fileURLWithPath: tool.path + ".frames"))
        let clip = Data([0x31, UInt8(text.utf8.count)]) + Data(count: 7) + Data(text.utf8)
        var expected = clip + clip + clip
        expected.append(Data([0x34]) + Data(count: 8))
        expected.append(Data([0x32, 1]) + Data(count: 7))
        expected.append(Data([0x32]) + Data(count: 8))
        XCTAssertEqual(bytes, expected)
    }

    @MainActor func testTypingRequiresOptInAndEscClosesKeyboard() async throws {
        let tool = try sink(), hid = IOSHIDControl(), model = IOSMirrorModel(pendingRelease: nil)
        try await hid.start(helper: tool, serial: "test") {}
        model.attachHID(hid)
        func down(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                          timestamp: 0, windowNumber: 0, context: nil, characters: "",
                                          charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
        }
        XCTAssertFalse(model.handleKeyboard(try down(0)))
        model.toggleTyping()
        XCTAssertFalse(model.handleKeyboard(try down(12, .command)))
        XCTAssertFalse(model.handleKeyboard(try down(9, .option)))
        XCTAssertTrue(model.handleKeyboard(try down(0, .shift)))
        XCTAssertTrue(model.handleKeyboard(try down(53)))
        XCTAssertFalse(model.typing)
        model.updateFrameSize(CGSize(width: 2000, height: 1000))
        model.toggleTyping()
        model.editGame()
        XCTAssertFalse(model.typing)
        XCTAssertFalse(model.handleKeyboard(try down(13)))
        await model.stop()?.value
        let bytes = try Data(contentsOf: URL(fileURLWithPath: tool.path + ".frames"))
        let close = Data([0x33]) + Data(count: 8)
        let pause = Data([0x37, 4]) + Data(count: 7)
        XCTAssertEqual(bytes, Data([0x30,4,0xe1]) + Data(count: 6) + close + close + pause)
    }
}
