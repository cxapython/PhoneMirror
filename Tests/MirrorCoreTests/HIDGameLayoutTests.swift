import XCTest
@testable import MirrorCore

final class HIDGameLayoutTests: XCTestCase {
    private let picture = CGSize(width: 2000, height: 1000)
    private let point = CGPoint(x: 0.72, y: 0.3)

    func testBlankLayoutReusesWASDAndRestoresStickWithoutStealingKeys() throws {
        var layout = HIDGameLayout(blank: true)
        XCTAssertTrue(layout.markers.allSatisfy { !$0.visible })
        try layout.bind(.w, at: point)
        let button = try XCTUnwrap(layout.markers.last)
        XCTAssertThrowsError(try layout.setVisible(true, id: "stick"))
        XCTAssertFalse(layout.isVisible(.stick))
        var input = HIDGameInput(layout: layout, picture: picture)
        XCTAssertTrue(input.look(dx: 10, dy: 1).isEmpty)
        XCTAssertTrue(input.zoom(1).isEmpty)
        XCTAssertEqual(input.key(.w, down: true), [[point, nil, nil, nil, nil]])
        try layout.setVisible(false, id: button.id)
        try layout.setVisible(true, id: "stick")
        XCTAssertThrowsError(try layout.setVisible(true, id: button.id))
        XCTAssertThrowsError(try layout.bind(.a, at: point))
        try layout.setVisible(true, id: "look")
        input = HIDGameInput(layout: layout, picture: picture)
        XCTAssertEqual(input.key(.w, down: true).first?[0], layout[.stick])
        XCTAssertEqual(input.look(dx: 5, dy: 10).first?[1], layout[.look])
    }

    func testRebindMoveDeleteAndRoundTrip() throws {
        var layout = HIDGameLayout()
        XCTAssertThrowsError(try layout.bind(.rightMouse, at: point, replacing: "attack"))
        XCTAssertEqual(layout, HIDGameLayout())
        try layout.bind(.r, at: point, replacing: "dash")
        layout.move("dash", to: point)
        try layout.bind(.rightMouse, at: .zero)
        layout.remove("jump")
        layout.remove("look")
        let decoded = try JSONDecoder().decode(HIDGameLayout.self, from: JSONEncoder().encode(layout))
        XCTAssertEqual(decoded, layout)
        XCTAssertTrue(decoded.isVisible(.look))
        XCTAssertFalse(decoded.isVisible(.jump))
        var game = HIDGameInput(layout: decoded, picture: picture)
        XCTAssertTrue(game.key(.space, down: true).isEmpty)
        XCTAssertTrue(game.key(.shift, down: true).isEmpty)
        XCTAssertEqual(game.key(.r, down: true).last?[0], point)
        XCTAssertEqual(game.key(.rightMouse, down: true).last, [point, .zero, nil, nil, nil])
        XCTAssertEqual(game.key(.r, down: false).last, [nil, .zero, nil, nil, nil])
        XCTAssertEqual(game.key(.rightMouse, down: false).last, Array(repeating: nil, count: 5))
    }

    func testAndroidCustomTouchPacketsAndRelease() throws {
        var layout = HIDGameLayout(blank: true)
        try layout.bind(.middleMouse, at: CGPoint(x: 0.5, y: 0.25))
        var input = HIDGameInput(layout: layout, picture: picture)
        var contacts = AndroidGameTouches()
        let size = try XCTUnwrap(AndroidMirrorSize(width: 2000, height: 1000))
        let down = try XCTUnwrap(contacts.update(XCTUnwrap(input.key(.middleMouse, down: true).last), size: size))
        XCTAssertEqual(down[1], 0)
        XCTAssertEqual(down[10..<18], Data([0, 0, 3, 232, 0, 0, 0, 250]))
        let up = try XCTUnwrap(contacts.update(XCTUnwrap(input.key(.middleMouse, down: false).last), size: size))
        XCTAssertEqual(up[1], 1)
        XCTAssertEqual(up[9], down[9])
        XCTAssertTrue(contacts.release().isEmpty)
    }

    func testRejectMalformedLayoutsAndDuplicateBindings() throws {
        let data = try JSONEncoder().encode(HIDGameLayout())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let markers = try XCTUnwrap(object["markers"] as? [[String: Any]])
        func reject(_ field: String, _ value: Any) throws {
            var changed = object
            changed[field] = value
            let bytes = try JSONSerialization.data(withJSONObject: changed)
            XCTAssertThrowsError(try JSONDecoder().decode(HIDGameLayout.self, from: bytes), field)
        }
        try reject("version", 99)
        try reject("sensitivity", 12)
        try reject("stickRadius", -0.5)
        try reject("markers", markers + [markers[2]])
        try reject("markers", Array(markers.dropFirst()))
        for keys in [["w"], ["rightMouse"], ["escape"], ["f", "f"], []] {
            var changed = markers
            changed[2]["keys"] = keys
            try reject("markers", changed)
        }
        var changed = markers
        changed[2]["point"] = [-0.1, 2]
        try reject("markers", changed)
    }
}
