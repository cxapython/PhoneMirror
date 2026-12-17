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
            let game = IOSGameMode()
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
