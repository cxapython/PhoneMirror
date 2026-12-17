import Foundation
import XCTest
@testable import MirrorCore

final class IOSWDAControlTests: XCTestCase {
    private let session = "550e8400-e29b-41d4-a716-446655440000"

    func testOpensSendsTapAndSwipeAndDeletesOnlyItsOwnSession() async throws {
        let fixture = Fixture(id: session, sizes: [(414, 736), (414, 736), (736, 414)])
        let control = try await IOSWDAControl.connect(send: { try await fixture.send($0) }, close: {})
        let point = try XCTUnwrap(IOSWDAPoint(x: 0.5, y: 0.25))
        try await control.gesture(from: point, to: nil, frameWidth: 1080, frameHeight: 1920)
        let edge = try XCTUnwrap(IOSWDAPoint(x: 1.0, y: 0.0))
        try await control.gesture(from: point, to: edge, frameWidth: 1920, frameHeight: 1080)
        await control.disconnect()
        await control.disconnect()
        let requests = await fixture.requests
        let base = "/session/\(session)"
        XCTAssertEqual(requests.map { "\($0.method) \($0.path)" }, [
            "GET /status", "POST /session", "GET \(base)/window/size", "GET \(base)/window/size", "POST \(base)/actions",
            "GET \(base)/window/size", "POST \(base)/actions", "DELETE \(base)"
        ])
        let tap = try actions(from: requests[4])
        XCTAssertEqual(tap.map { $0["type"] as? String }, ["pointerMove", "pointerDown", "pause", "pointerUp"])
        XCTAssertEqual(tap.first?["x"] as? Int, 207)
        XCTAssertEqual(tap.first?["y"] as? Int, 184)
        let swipe = try actions(from: requests[6])
        XCTAssertEqual(swipe.map { $0["type"] as? String }, ["pointerMove", "pointerDown", "pointerMove", "pointerUp"])
        XCTAssertEqual(swipe[2]["x"] as? Int, 735)
        XCTAssertEqual(swipe[2]["y"] as? Int, 0)
        XCTAssertEqual(swipe[2]["duration"] as? Int, 260)
    }

    func testLocalActionsUseOnlySelectedSession() async throws {
        let fixture = Fixture(id: session)
        let control = try await IOSWDAControl.connect(send: { try await fixture.send($0) }, close: {})
        try await control.perform(.home)
        try await control.perform(.text("测试 🌐"))
        try await control.perform(.dismissKeyboard)
        for invalid in ["", "a\0", String(repeating: "a", count: 513)] {
            do { try await control.perform(.text(invalid)); XCTFail("invalid text") }
            catch IOSWDAError.command { }
        }
        await control.disconnect()
        do { try await control.perform(.home); XCTFail("closed session") } catch is CancellationError { }
        let requests = await fixture.requests
        XCTAssertEqual(requests.dropFirst(3).map(\.path), ["/wda/homescreen", "/session/\(session)/wda/keys",
            "/session/\(session)/wda/keyboard/dismiss", "/session/\(session)"])
        let body = try JSONDecoder().decode([String: [String]].self, from: XCTUnwrap(requests[4].body))
        XCTAssertEqual(body["value"], ["测试 🌐"])
    }

    func testRefusesExistingWDASessionWithoutReplacingIt() async {
        let fixture = Fixture(id: session, active: true)
        do {
            _ = try await IOSWDAControl.connect(send: { try await fixture.send($0) }, close: {})
            XCTFail("accepted occupied WDA")
        } catch {
            guard case IOSWDAError.occupied = error else { return XCTFail("\(error)") }
        }
        let paths = await fixture.requests.map(\.path)
        XCTAssertEqual(paths, ["/status"])
    }

    func testFailsClosedWhenCaptureAndTouchOrientationDiffer() async throws {
        let fixture = Fixture(id: session)
        let control = try await IOSWDAControl.connect(send: { try await fixture.send($0) }, close: {})
        let point = try XCTUnwrap(IOSWDAPoint(x: 0.5, y: 0.5))
        do {
            try await control.gesture(from: point, to: nil, frameWidth: 1920, frameHeight: 1080)
            XCTFail("mismatched orientation accepted")
        } catch {
            guard case IOSWDAError.wrongOrientation = error else { return XCTFail("\(error)") }
        }
        await control.disconnect()
        let paths = await fixture.requests.map(\.path)
        XCTAssertFalse(paths.contains(where: { $0.hasSuffix("/actions") }))
        XCTAssertNil(IOSWDAPoint(x: -0.1, y: 0.5))
        XCTAssertNil(IOSWDAPoint(x: .nan, y: 0.5))
    }

    func testCleansUpNewSessionWhenWindowSizeIsInvalid() async {
        let fixture = Fixture(id: session, sizes: [(0, 736)])
        do {
            _ = try await IOSWDAControl.connect(send: { try await fixture.send($0) }, close: {})
            XCTFail("invalid window size accepted")
        } catch {
            guard case IOSWDAError.invalidResponse = error else { return XCTFail("\(error)") }
        }
        let requests = await fixture.requests
        XCTAssertEqual(requests.last?.method, "DELETE")
        XCTAssertEqual(requests.last?.path, "/session/\(session)")
    }

    private func actions(from request: IOSWDAControl.Request) throws -> [[String: Any]] {
        let data = try XCTUnwrap(request.body)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let pointer = try XCTUnwrap((object["actions"] as? [[String: Any]])?.first)
        XCTAssertEqual((pointer["parameters"] as? [String: String])?["pointerType"], "touch")
        return try XCTUnwrap(pointer["actions"] as? [[String: Any]])
    }

    private actor Fixture {
        let id: String
        let active: Bool
        var sizes: [(Int, Int)]
        private(set) var requests: [IOSWDAControl.Request] = []

        init(id: String, active: Bool = false, sizes: [(Int, Int)] = []) {
            self.id = id
            self.active = active
            self.sizes = sizes
        }

        func send(_ request: IOSWDAControl.Request) throws -> IOSWDAControl.Reply {
            requests.append(request)
            let raw: String
            switch request.path {
            case "/status":
                raw = """
                    {"sessionId":\(active ? "\"\(id)\"" : "null"),"value":{"ready":true,"build":{"productBundleIdentifier":"com.facebook.WebDriverAgentRunner"}}}
                    """
            case "/session": raw = "{\"sessionId\":\"\(id)\",\"value\":{\"sessionId\":\"\(id)\"}}"
            case "/session/\(id)/window/size":
                let size = sizes.isEmpty ? (414, 736) : sizes.removeFirst()
                raw = "{\"sessionId\":\"\(id)\",\"value\":{\"width\":\(size.0),\"height\":\(size.1)}}"
            default: raw = "{\"sessionId\":\"\(id)\",\"value\":null}"
            }
            return try JSONDecoder().decode(IOSWDAControl.Reply.self, from: Data(raw.utf8))
        }
    }
}
