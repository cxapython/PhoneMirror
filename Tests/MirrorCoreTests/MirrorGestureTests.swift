import AppKit
import XCTest
@testable import MirrorCore

final class MirrorGestureTests: XCTestCase {
    let center = CGPoint(x: 0.5, y: 0.5)
    let picture = CGSize(width: 320, height: 640)

    func testStrokeSamplesPathAndPreservesHold() throws {
        var stroke = try XCTUnwrap(MirrorGesture.Stroke(start: center, picture: picture))
        stroke.sample(.zero, elapsed: 0.01)
        stroke.sample(CGPoint(x: 0.8, y: 0.5), elapsed: 0.6)
        stroke.sample(CGPoint(x: 0.8, y: 0.8), elapsed: 0.8)
        let gesture = try XCTUnwrap(stroke.finish(center, elapsed: 1))
        XCTAssertEqual(gesture.steps.map(\.milliseconds), [0, 560, 40, 200, 200])
        XCTAssertEqual(gesture.steps[1].points, [center])
        let actions = try wda(gesture)
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(actions[0].compactMap { $0["type"] as? String },
                       ["pointerMove", "pointerDown", "pause", "pointerMove", "pointerMove", "pointerMove", "pointerUp"])
        XCTAssertEqual(actions[0][4]["y"] as? Int, 512)
    }

    func testLongPressBoundAndTapJitter() throws {
        var tap = try XCTUnwrap(MirrorGesture.Stroke(start: center, picture: picture))
        XCTAssertEqual(tap.finish(CGPoint(x: 0.501, y: 0.5), elapsed: 0.1)?.steps.last?.milliseconds, 55)
        var hold = try XCTUnwrap(MirrorGesture.Stroke(start: center, picture: picture))
        XCTAssertEqual(hold.finish(center, elapsed: 12)?.steps.last?.milliseconds, 3000)
        XCTAssertNil(MirrorGesture.Stroke(start: CGPoint(x: -1, y: 1), picture: picture))
    }

    func testScrollAndPinchStayInFrame() throws {
        XCTAssertNil(MirrorGesture.scroll(at: center, delta: .zero))
        XCTAssertNil(MirrorGesture.pinch(at: center, amount: .nan))
        let scroll = try XCTUnwrap(MirrorGesture.scroll(at: .zero, delta: CGPoint(x: -0.4, y: -1)))
        XCTAssertGreaterThan(scroll.steps[0].points[0].y, scroll.steps[1].points[0].y)
        for amount: CGFloat in [-4, 4] {
            let pinch = try XCTUnwrap(MirrorGesture.pinch(at: .zero, amount: amount))
            for step in pinch.steps + scroll.steps {
                for p in step.points { XCTAssertTrue((0...1).contains(p.x) && (0...1).contains(p.y)) }
            }
            let actions = try wda(pinch)
            XCTAssertEqual(actions.count, 2)
            XCTAssertEqual(actions[0].count, actions[1].count)
            XCTAssertEqual(actions[1][2]["duration"] as? Int, 240)
            XCTAssertEqual(pinch.steps[0].points[0].x > pinch.steps[1].points[0].x, amount > 0)
        }
    }

    private func wda(_ gesture: MirrorGesture) throws -> [[[String: Any]]] {
        let payload = try IOSWDAControl.gestureBody(gesture, width: 320, height: 640)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        let fingers = try XCTUnwrap(body["actions"] as? [[String: Any]])
        return try fingers.map { try XCTUnwrap($0["actions"] as? [[String: Any]]) }
    }

    func testLiveAndroidMovesBeforeReleaseAndStopsOnCancel() throws {
        let size = try XCTUnwrap(AndroidMirrorSize(width: 320, height: 640))
        let pointer = MirrorPointer(start: center)
        var packets = [Data]()
        try pointer.stream(size: size, active: { packets.count < 2 }) { packet in
            packets.append(packet)
            if packets.count == 1 { pointer.move(to: .zero) }
        }
        XCTAssertEqual(packets.map { $0[1] }, [0, 2, 1])
        XCTAssertEqual(packets.last, MirrorInput.touch(1, at: .zero, size: size))
        let drag = MirrorPointer(start: center)
        drag.end(at: .zero)
        drag.move(to: center)
        packets = []
        try drag.stream(size: size, active: { true }) { packets.append($0) }
        XCTAssertEqual(packets.map { $0[1] }, [0, 2, 1])
        XCTAssertEqual(packets.last, MirrorInput.touch(1, at: .zero, size: size))
    }

    func testAndroidReleasesBothFingersOnCancel() throws {
        let pinch = try XCTUnwrap(MirrorGesture.pinch(at: center, amount: 0.25))
        let size = try XCTUnwrap(AndroidMirrorSize(width: 320, height: 640))
        var packets = [Data]()
        try pinch.play(size: size, active: { packets.count < 4 }) { packets.append($0) }
        XCTAssertEqual(packets.map { $0[1] }, [0, 0, 2, 2, 1, 1])
        XCTAssertEqual(packets.map { $0[9] }, [254, 253, 254, 253, 253, 254])
    }

    func testVisionReadsSyntheticFrame() throws {
        let image = NSImage(size: NSSize(width: 760, height: 180), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            NSString(string: "PHONE 12345").draw(at: CGPoint(x: 32, y: 45), withAttributes: [
                .font: NSFont.systemFont(ofSize: 72), .foregroundColor: NSColor.black])
            return true
        }
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let text = try MirrorOCR.text(in: cg)
        XCTAssertTrue(text.uppercased().contains("PHONE"), text)
    }
}
