import AppKit
import XCTest
@testable import MirrorCore
@testable import PhoneMirror

/// Exercise AppKit event routing and HID packet output, not the phone or the game UI.
final class GameKeyMappingTests: XCTestCase {
    private enum Button {
        case key(UInt16), shift(UInt16), leftMouse, rightMouse

        func event(down: Bool) throws -> NSEvent {
            switch self {
            case .key(let code), .shift(let code):
                let shift: Bool
                if case .shift = self { shift = true } else { shift = false }
                return try XCTUnwrap(NSEvent.keyEvent(
                    with: shift ? .flagsChanged : (down ? .keyDown : .keyUp),
                    location: .zero, modifierFlags: shift && down ? .shift : [], timestamp: 0,
                    windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                    isARepeat: false, keyCode: code))
            case .leftMouse, .rightMouse:
                let type: NSEvent.EventType
                if case .leftMouse = self { type = down ? .leftMouseDown : .leftMouseUp }
                else { type = down ? .rightMouseDown : .rightMouseUp }
                return try XCTUnwrap(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [],
                    timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
        }
    }

    @MainActor func testIPhonePresetAndPerProfileVisibility() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let game = MirrorGameMode(defaults: defaults)
        XCTAssertEqual(game.layout[.stick], CGPoint(x: 0.194, y: 0.765))
        let sink = Capture()
        game.attachInput(sink, size: CGSize(width: 2656, height: 1216))
        let shortcuts: [(UInt16, CGPoint)] = [
            (3, CGPoint(x: 0.645, y: 0.497)),  // F
            (46, CGPoint(x: 0.156, y: 0.140)), // M
            (11, CGPoint(x: 0.863, y: 0.055)), // B
            (8, CGPoint(x: 0.906, y: 0.055))   // C
        ]
        for (code, point) in shortcuts {
            XCTAssertTrue(game.handle(try Button.key(code).event(down: true)))
            XCTAssertEqual(sink.last.compactMap { $0 }, [point])
            XCTAssertTrue(game.handle(try Button.key(code).event(down: false)))
            XCTAssertTrue(sink.last.compactMap { $0 }.isEmpty)
        }
        game.exit()
        XCTAssertFalse(game.layout.isVisible(.four))
        XCTAssertTrue(game.layout.isVisible(.three))
        game.duplicate(as: "custom")
        game.layout[.four] = CGPoint(x: 0.81, y: 0.32)
        game.setVisible(true, for: .four)
        let restored = MirrorGameMode(defaults: defaults)
        XCTAssertTrue(restored.layout.isVisible(.four))
        XCTAssertEqual(restored.layout[.four], CGPoint(x: 0.81, y: 0.32))
        restored.select("原神")
        XCTAssertFalse(restored.layout.isVisible(.four))
        restored.useScope("android.example")
        XCTAssertEqual(restored.layout, HIDGameLayout())
    }

    @MainActor func testCameraDirectionFollowsScriptWhenCopiedAndReloaded() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let game = MirrorGameMode(defaults: defaults)
        let sink = Capture()
        let size = CGSize(width: 2656, height: 1216)
        func check(direction: CGFloat) throws {
            game.attachInput(sink, size: size)
            defer { game.exit() }
            let center = game.layout[.look]
            for delta: Int64 in [12, -12] {
                game.resetAfterRotation(size: size)
                let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                                 mouseCursorPosition: .zero, mouseButton: .left))
                event.setIntegerValueField(.mouseEventDeltaX, value: delta)
                event.setIntegerValueField(.mouseEventDeltaY, value: -delta)
                XCTAssertTrue(game.handle(try XCTUnwrap(NSEvent(cgEvent: event))))
                game.flushMotion()
                let point = try XCTUnwrap(sink.last.compactMap { $0 }.first)
                XCTAssertGreaterThan((point.x - center.x) * CGFloat(delta) * direction, 0)
                XCTAssertLessThan((point.y - center.y) * CGFloat(delta) * direction, 0)
            }
        }
        try check(direction: 1)
        game.duplicate(as: "custom")
        try check(direction: 1)
        game.layout.swipeFollowsMouse = false
        game.select("原神")
        try check(direction: 1)
        game.select("custom")
        try check(direction: -1)
        game.useScope("android.example")
        try check(direction: -1)
    }

    @MainActor func testIndependentGameProfilesAndEscapeRelease() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let game = MirrorGameMode(scope: "android.example.a", defaults: defaults)
        game.duplicate(as: "custom")
        game.layout[.attack] = CGPoint(x: 0.2, y: 0.4)
        game.save()
        let restored = MirrorGameMode(scope: "android.example.a", defaults: defaults)
        XCTAssertEqual(restored.profile, "custom")
        XCTAssertEqual(restored.layout, game.layout)
        restored.useScope("android.example.b")
        XCTAssertEqual(restored.profile, "原神")
        restored.useScope("android.example.a")
        XCTAssertEqual(restored.layout, game.layout)
        XCTAssertEqual(MirrorGameMode(scope: "android.example.b", defaults: defaults).names, ["原神"])
        XCTAssertEqual(MirrorGameMode(defaults: defaults).names, ["原神"])
        let sink = Capture()
        game.attachInput(sink, size: CGSize(width: 1920, height: 1080))
        for button in [Button.key(13), .leftMouse, .key(49), .key(14), .shift(56)] {
            XCTAssertTrue(game.handle(try button.event(down: true)))
        }
        XCTAssertEqual(sink.last.compactMap { $0 }.count, 5)
        XCTAssertTrue(game.handle(try Button.key(53).event(down: true)))
        XCTAssertEqual(game.mode, .idle)
        XCTAssertEqual(sink.cancellations, 1)
        XCTAssertFalse(game.handle(try Button.leftMouse.event(down: false)))
    }

    @MainActor private final class Capture: GameTouchSink {
        var last = HIDGameInput.Frame()
        var cancellations = 0
        func sendGameFrame(_ frame: HIDGameInput.Frame) -> Bool { last = frame; return true }
        func cancelInput() { cancellations += 1 }
    }

    @MainActor func testLandscapeButtonPackets() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sink = directory.appendingPathComponent("capture")
        try "#!/bin/sh\necho READY\nexec /bin/cat > \"$0.frames\"\n".write(to: sink, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sink.path)

        let size = CGSize(width: 2400, height: 1080)
        let layout = HIDGameLayout()
        let center = layout[.stick]
        let dy = layout.stickRadius, dx = dy * size.height / size.width
        let buttons: [(Button, [CGPoint])] = [
            (.key(13), [center, CGPoint(x: center.x, y: center.y - dy)]), // W
            (.key(0), [center, CGPoint(x: center.x - dx, y: center.y)]),  // A
            (.key(1), [center, CGPoint(x: center.x, y: center.y + dy)]),  // S
            (.key(2), [center, CGPoint(x: center.x + dx, y: center.y)]),  // D
            (.key(49), [layout[.jump]]), (.key(14), [layout[.skill]]),
            (.key(12), [layout[.burst]]), (.key(3), [layout[.interact]]),
            (.key(18), [layout[.one]]), (.key(19), [layout[.two]]),
            (.key(20), [layout[.three]]), (.key(21), [layout[.four]]),
            (.key(46), [layout[.map]]), (.key(11), [layout[.bag]]), (.key(8), [layout[.party]]),
            (.shift(56), [layout[.dash]]), (.shift(60), [layout[.dash]]),
            (.leftMouse, [layout[.attack]]), (.rightMouse, [layout[.dash]])
        ]
        for right in [true, false] {
            let game = MirrorGameMode()
            let controller = IOSHIDControl()
            try await controller.start(helper: sink, serial: "fixture") { XCTFail("Unexpected helper exit") }
            controller.orientation = right ? .portRight : .portLeft
            game.layout = layout
            game.attachInput(controller, size: size)
            for (button, _) in buttons {
                XCTAssertTrue(game.handle(try button.event(down: true)), "\(button) down")
                XCTAssertTrue(game.handle(try button.event(down: false)), "\(button) up")
            }
            await controller.disconnect()
            let data = try Data(contentsOf: URL(fileURLWithPath: sink.path + ".frames"))
            let packetSize = 21
            let expectedCount = buttons.reduce(0) { $0 + $1.1.count + 1 }
            guard data.count == packetSize * expectedCount else {
                XCTFail("Expected \(expectedCount) packets, received \(data.count) bytes")
                continue
            }
            var offset = 0
            for (button, points) in buttons {
                let label = "\(button), port on right: \(right)"
                for point in points {
                    XCTAssertEqual(data[offset], 0x81, label)
                    // Decode independently of the production rotation and serialization functions.
                    let x = CGFloat(Int(data[offset + 1]) + 256 * Int(data[offset + 2])) / 65535
                    let y = CGFloat(Int(data[offset + 3]) + 256 * Int(data[offset + 4])) / 65535
                    XCTAssertEqual(right ? y : 1 - y, point.x, accuracy: 1 / 65535, label)
                    XCTAssertEqual(right ? 1 - x : x, point.y, accuracy: 1 / 65535, label)
                    offset += packetSize
                }
                XCTAssertEqual(data[offset], 0x80, "Missing release: \(label)")
                offset += packetSize
            }
        }
    }
}
