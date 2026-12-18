import XCTest
@testable import MirrorCore

final class AndroidGameTests: XCTestCase {
    private let size = AndroidMirrorSize(width: 1920, height: 1080)!

    func testSimultaneousStickCameraAttackJumpSkillAndIndependentLifts() throws {
        var contacts = AndroidGameTouches()
        var input = HIDGameInput(layout: HIDGameLayout(), picture: CGSize(width: 1920, height: 1080))
        func send(_ frames: [HIDGameInput.Frame]) throws -> Data {
            var bytes = Data()
            for frame in frames { bytes.append(try XCTUnwrap(contacts.update(frame, size: size))) }
            return bytes
        }
        func events(_ bytes: Data) -> [String] {
            XCTAssertEqual(bytes.count % 32, 0)
            return stride(from: 0, to: bytes.count, by: 32).map { offset in
                XCTAssertEqual(bytes[offset], 2)
                XCTAssertEqual(bytes[offset + 2 ..< offset + 9], Data(count: 7))
                XCTAssertEqual(bytes[offset + 18 ..< offset + 22], Data([7,128,4,56]))
                XCTAssertEqual(bytes[offset + 22], bytes[offset + 1] == 1 ? 0 : 255)
                return "\(bytes[offset + 1]):\(bytes[offset + 9])"
            }
        }
        let stick = try send(input.key(.w, down: true))
        XCTAssertEqual(events(stick), ["0:0", "2:0"])
        XCTAssertEqual(stick[10..<18], Data([0,0,1,28, 0,0,3,65])) // 284, 833
        XCTAssertEqual(events(try send(input.look(dx: 3, dy: 4))), ["0:1", "2:1"])
        XCTAssertEqual(events(try send(input.key(.leftMouse, down: true))), ["0:2"])
        XCTAssertEqual(events(try send(input.key(.space, down: true))), ["0:3"])
        XCTAssertEqual(events(try send(input.key(.e, down: true))), ["0:4"])
        XCTAssertEqual(events(try send(input.key(.leftMouse, down: false))), ["1:2"])
        XCTAssertEqual(events(try send(input.look(dx: 10, dy: 12))), ["2:1"])
        XCTAssertEqual(events(try send(input.key(.shift, down: true))), ["0:2"])
        XCTAssertEqual(events(contacts.release()), ["1:0", "1:1", "1:2", "1:3", "1:4"])
        XCTAssertTrue(contacts.release().isEmpty)
    }

    func testOnlyUseForegroundPackageAsGameProfileKey() {
        XCTAssertEqual(AndroidAppPackage.focused(in: "mCurrentFocus=Window{abc u0 com.example.game/.Play}"), "com.example.game")
        XCTAssertNil(AndroidAppPackage.focused(in: "mCurrentFocus=null"))
        XCTAssertNil(AndroidAppPackage.focused(in: "mCurrentFocus=Window{abc u0 invalid-app/.Play}"))
    }

    func testRejectedSnapshotNeverChangesActiveFingers() throws {
        var contacts = AndroidGameTouches()
        let frame: HIDGameInput.Frame = [CGPoint(x: 1, y: 1), nil, nil, nil, nil]
        let down = try XCTUnwrap(contacts.update(frame, size: size))
        XCTAssertEqual(down[10..<18], Data([0,0,7,127, 0,0,4,55]))
        XCTAssertNil(contacts.update([], size: size))
        XCTAssertNil(contacts.update([nil, CGPoint(x: -1, y: 1), nil, nil, nil], size: size))
        XCTAssertNil(contacts.update(frame, size: AndroidMirrorSize(width: 960, height: 540)!))
        XCTAssertEqual(contacts.update(frame, size: size), Data())
        XCTAssertEqual(contacts.release().count, 32)
    }
}
