import Foundation
import XCTest
@testable import MirrorCore

final class IOSWDARunnerTests: XCTestCase {
    let team = WDASigning(" ab12cd34ef ")!

    func testSigningAccountFailureTakesPriorityOverMissingProfile() {
        for detail in ["No Accounts: Add a new account in Accounts settings.", "No Account for Team 'AB12CD34EF'."] {
            let log = "error: No profiles found\n/var/folders/temp/package/WebDriverAgent.xcodeproj: error: \(detail)"
            let message = IOSWDARunner.failureMessage(log: log, signing: team)
            XCTAssertTrue(message.contains("Apple Accounts"))
            XCTAssertTrue(message.contains(team.team))
            XCTAssertFalse(message.contains("/var/"))
            XCTAssertFalse(message.contains("开发者模式"))
        }
        let other = IOSWDARunner.failureMessage(log: "error: Device is locked", signing: team)
        XCTAssertTrue(other.contains("Device is locked"))
    }

    func testSigningAndDestinationAreScoped() throws {
        XCTAssertEqual(team.team, "AB12CD34EF")
        XCTAssertEqual(team.bundleID, "com.cxapython.phonemirror.wda.ab12cd34ef")
        for value in ["", "123", "AB12CD34EF\nOTHER=1", "AB12CD34E/", "AB12CD34Eß"] {
            XCTAssertNil(WDASigning(value))
        }
        let id = "00008020-000A1234567890BC"
        let device = DeviceScanner.iosDevice(id: id, properties: [:], fallback: .connected)
        let project = URL(fileURLWithPath: "/tmp/test build/WebDriverAgent.xcodeproj")
        let args = try IOSWDARunner.arguments(project: project, device: device, signing: team)
        XCTAssertTrue(args.contains(project.path))
        XCTAssertTrue(args.contains("platform=iOS,id=\(id)"))
        XCTAssertTrue(args.contains("DEVELOPMENT_TEAM=AB12CD34EF"))
        XCTAssertTrue(args.contains("-allowProvisioningUpdates"))
        XCTAssertTrue(args.contains("-allowProvisioningDeviceRegistration"))
        XCTAssertFalse(args.contains { $0.hasPrefix("PRODUCT_BUNDLE_IDENTIFIER=") })
        XCTAssertEqual(args.last, "test")
        let other = DeviceScanner.iosDevice(id: "\(id),name=other", properties: [:], fallback: .connected)
        XCTAssertThrowsError(try IOSWDARunner.arguments(project: project, device: other, signing: team))
    }

    func testArchiveIntegrityAndPrivateProject() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("WDA Test \(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let bad = root.appendingPathComponent("invalid.tgz")
        try Data("not WDA".utf8).write(to: bad)
        XCTAssertThrowsError(try IOSWDARunner.prepare(archive: bad, directory: root, signing: team))
        let project = try IOSWDARunner.prepare(archive: IOSWDARunner.archive(), directory: root, signing: team)
        let settings = try String(contentsOf: project.appendingPathComponent("project.pbxproj"), encoding: .utf8)
        XCTAssertTrue(settings.contains("PRODUCT_BUNDLE_IDENTIFIER = \(team.bundleID);"))
        XCTAssertTrue(settings.contains("PRODUCT_BUNDLE_IDENTIFIER = com.facebook.WebDriverAgentLib;"))
        let server = try String(contentsOf: root.appendingPathComponent("package/WebDriverAgentLib/Routing/FBWebServer.m"), encoding: .utf8)
        XCTAssertTrue(server.contains("@\"127.0.0.1\""))
        XCTAssertFalse(server.contains("[self initScreenshotsBroadcaster];"))
    }

    private actor Runner: WDARunning {
        nonisolated let signing = WDASigning("AB12CD34EF")!
        private(set) var stops = 0
        private(set) var requests = [String]()
        nonisolated func checkRunning() throws {}
        nonisolated func expiration() -> Date? { nil }
        func stop() { stops += 1 }
        func send(_ request: IOSWDAControl.Request, bundle: String? = nil) throws -> IOSWDAControl.Reply {
            requests.append(request.path)
            if requests.count == 1 { throw URLError(.networkConnectionLost) }
            let id = "550e8400-e29b-41d4-a716-446655440000"
            let reply: String
            switch request.path {
            case "/status": reply = #"{"value":{"ready":true,"build":{"productBundleIdentifier":"\#(bundle ?? signing.bundleID)"}}}"#
            case "/session": reply = #"{"sessionId":"\#(id)"}"#
            default: reply = #"{"value":{"width":375,"height":667}}"#
            }
            return try JSONDecoder().decode(IOSWDAControl.Reply.self, from: Data(reply.utf8))
        }
    }

    func testOptInStartsOfflineRunnerAndStopsExactlyOnce() async throws {
        let runner = Runner()
        let session = try await IOSWDAControl.connect(send: { try await runner.send($0) }, close: {}, startIfOffline: { runner })
        let managed = await session.managesRunner
        XCTAssertTrue(managed)
        await session.disconnect()
        await session.disconnect()
        let stops = await runner.stops
        XCTAssertEqual(stops, 1)
    }

    func testUnexpectedRunnerNeverGetsSession() async {
        let runner = Runner()
        do {
            _ = try await IOSWDAControl.connect(send: { try await runner.send($0, bundle: "other") }, close: {}, startIfOffline: { runner })
            XCTFail("unexpectedly connected")
        } catch IOSWDAError.invalidResponse {} catch { XCTFail("\(error)") }
        let requests = await runner.requests, stops = await runner.stops
        XCTAssertEqual(requests, ["/status", "/status"])
        XCTAssertEqual(stops, 1)
    }

    func testNoInstallOnDefaultOrBusySession() async {
        let runner = Runner()
        do {
            _ = try await IOSWDAControl.connect(send: { try await runner.send($0) }, close: {})
            XCTFail("unexpectedly connected")
        } catch IOSWDAError.unavailable {} catch { XCTFail("\(error)") }
        do {
            _ = try await IOSWDAControl.connect(send: { _ in
                let json = #"{"value":{"ready":true,"sessionId":"in-use","build":{"productBundleIdentifier":"existing"}}}"#
                return try JSONDecoder().decode(IOSWDAControl.Reply.self, from: Data(json.utf8))
            }, close: {}, startIfOffline: { XCTFail("must not install"); return runner })
            XCTFail("unexpectedly connected")
        } catch IOSWDAError.occupied {} catch { XCTFail("\(error)") }
    }

    func testCancelWhileWaitingForWDAStopsBuild() async {
        let runner = Runner()
        let started = expectation(description: "launched")
        let task = Task {
            try await IOSWDAControl.connect(send: { _ in throw URLError(.networkConnectionLost) }, close: {},
                                           startIfOffline: { started.fulfill(); return runner })
        }
        await fulfillment(of: [started], timeout: 2)
        task.cancel()
        do { _ = try await task.value; XCTFail("not cancelled") }
        catch is CancellationError {} catch { XCTFail("\(error)") }
        let stops = await runner.stops
        XCTAssertEqual(stops, 1)
    }
}
