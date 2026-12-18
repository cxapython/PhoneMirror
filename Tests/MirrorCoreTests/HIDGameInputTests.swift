import XCTest
@testable import MirrorCore

final class HIDGameInputTests: XCTestCase {
    private let picture = CGSize(width: 2000, height: 1000)
    private let layout = HIDGameLayout()

    func testHiddenBindingsPreserveLegacyLayoutAndNeverSendTouches() throws {
        let old = Data(#"{"positions":{"four":[0.72,0.31]},"stickRadius":0.12,"sensitivity":1}"#.utf8)
        var custom = try JSONDecoder().decode(HIDGameLayout.self, from: old)
        XCTAssertTrue(custom.isVisible(.four))
        for target in [HIDGameLayout.Target.four, .look, .stick, .dash] {
            custom.setVisible(false, for: target)
        }
        var restored = try JSONDecoder().decode(HIDGameLayout.self, from: JSONEncoder().encode(custom))
        var game = HIDGameInput(layout: restored, picture: picture)
        let attack = game.key(.leftMouse, down: true).last
        for key in [HIDGameInput.Key.four, .w, .shift, .rightMouse] {
            XCTAssertTrue(game.key(key, down: true).isEmpty)
            XCTAssertTrue(game.key(key, down: false).isEmpty)
        }
        XCTAssertTrue(game.zoom(1).isEmpty)
        XCTAssertTrue(game.look(dx: 20, dy: 10).isEmpty)
        XCTAssertNotNil(attack)
        XCTAssertEqual(game.key(.leftMouse, down: false).last, Array(repeating: nil, count: 5))
        restored.setVisible(true, for: .four)
        game = HIDGameInput(layout: restored, picture: picture)
        XCTAssertEqual(game.key(.four, down: true).last?[0], CGPoint(x: 0.72, y: 0.31))
    }

    func testStickStartsAtCenterDiagonalIsNormalizedAndOppositesCancel() throws {
        var game = HIDGameInput(layout: layout, picture: picture)
        let center = layout[.stick]
        let start = game.key(.w, down: true)
        XCTAssertEqual(start.count, 2)
        XCTAssertEqual(start.first?[0], center)
        XCTAssertEqual(start.last?[0], CGPoint(x: center.x, y: center.y - layout.stickRadius))
        XCTAssertTrue(game.key(.w, down: true).isEmpty)
        let diagonal = try XCTUnwrap(game.key(.d, down: true).last?[0])
        XCTAssertGreaterThan(diagonal.x, center.x)
        XCTAssertLessThan(diagonal.y, center.y)
        XCTAssertEqual(hypot((diagonal.x - center.x) * 2, diagonal.y - center.y), layout.stickRadius, accuracy: 0.00001)
        XCTAssertEqual(game.key(.a, down: true).last, start.last)
        XCTAssertEqual(game.key(.s, down: true).last, Array(repeating: nil, count: 5))
        XCTAssertEqual(game.key(.s, down: false), start)
    }

    func testFiveFingersAndIndependentRelease() throws {
        var game = HIDGameInput(layout: layout, picture: picture)
        let move = try XCTUnwrap(game.key(.w, down: true).last)
        let camera = try XCTUnwrap(game.look(dx: 12, dy: 15).last)
        _ = game.key(.leftMouse, down: true)
        _ = game.key(.shift, down: true)
        let all = try XCTUnwrap(game.key(.e, down: true).last)
        XCTAssertEqual(all, [move[0], camera[1], layout[.attack], layout[.dash], layout[.skill]])
        XCTAssertTrue(game.key(.q, down: true).isEmpty)
        XCTAssertTrue(game.key(.q, down: false).isEmpty)
        XCTAssertTrue(game.key(.rightMouse, down: true).isEmpty)
        XCTAssertTrue(game.key(.shift, down: false).isEmpty)
        var expected = all
        expected[2] = nil
        XCTAssertEqual(game.key(.leftMouse, down: false).last, expected)
        expected[1] = nil
        XCTAssertEqual(game.endCamera().last, expected)
        expected[3] = nil
        XCTAssertEqual(game.key(.rightMouse, down: false).last, expected)
        expected[1] = layout[.jump]
        XCTAssertEqual(game.key(.space, down: true).last, expected)
    }

    func testPanAndWheelKeepOtherContacts() throws {
        var game = HIDGameInput(layout: layout, picture: picture)
        let held = game.key(.e, down: true).last
        XCTAssertEqual(game.look(dx: 900, dy: 0).last, held)
        let camera = game.look(dx: 5, dy: -6)
        XCTAssertEqual(camera.first?[1], layout[.look])
        let zoom = game.zoom(2)
        XCTAssertEqual(zoom.first, held)
        let spread = try XCTUnwrap(zoom.last)
        XCTAssertEqual(spread[0], layout[.skill])
        XCTAssertLessThan(try XCTUnwrap(spread[1]).x, layout[.look].x)
        XCTAssertGreaterThan(try XCTUnwrap(spread[2]).x, layout[.look].x)
        XCTAssertTrue(game.look(dx: 12, dy: 0).isEmpty)
        XCTAssertEqual(game.endCamera().last, held)
    }

    func testSavedLayoutAndPositionLimits() throws {
        var custom = layout
        custom[.interact] = CGPoint(x: 0.37, y: 0.84)
        custom[.jump] = CGPoint(x: -3, y: 4)
        custom.sensitivity = 1.75
        custom.stickRadius = 0.13
        let decoded = try JSONDecoder().decode(HIDGameLayout.self, from: JSONEncoder().encode(custom))
        XCTAssertEqual(decoded, custom)
        XCTAssertEqual(decoded[.jump], CGPoint(x: 0, y: 1))
        var game = HIDGameInput(layout: decoded, picture: picture)
        XCTAssertEqual(game.key(.f, down: true).last?[0], custom[.interact])
    }

    func testGameFrameWireFormatAndRotation() throws {
        let frame: HIDGameInput.Frame = [.zero, nil, CGPoint(x: 0.25, y: 0.5), nil, CGPoint(x: 1, y: 1)]
        let packet = try XCTUnwrap(IOSHIDControl.gameRecord(frame, orientation: .portRight))
        XCTAssertEqual(packet, Data([0x95, 255,255,0,0, 0,0,0,0, 0,128,0,64, 0,0,0,0, 0,0,255,255]))
        XCTAssertNil(IOSHIDControl.gameRecord([], orientation: .portrait))
        XCTAssertNil(IOSHIDControl.gameRecord([nil, nil, nil, nil, CGPoint(x: -1, y: 0)], orientation: .portLeft))
    }
}
