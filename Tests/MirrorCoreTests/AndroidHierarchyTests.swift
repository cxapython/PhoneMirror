import Foundation
import XCTest
@testable import MirrorCore

final class AndroidHierarchyTests: XCTestCase {
    func testDumpWithTrailerAndNestedNodes() throws {
        let xml = """
        <?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0"><node class="android.widget.FrameLayout"><node text="亮度 &amp; 显示" bounds="[0,0][12,40]" resource-id="settings:id/display"/><node text="secret" content-desc="secret" password="true"/></node></hierarchy>UI hierchary dumped to: /dev/tty
        """
        let result = try AndroidHierarchy.parse(Data(xml.utf8))
        XCTAssertEqual(result.nodes.map(\.depth), [0, 1, 1])
        XCTAssertEqual(result.nodes.map(\.parentID), [nil, 0, 0])
        XCTAssertEqual(result.nodes[1].title, "亮度 & 显示")
        XCTAssertTrue(result.nodes[1].matches("SETTINGS:ID/DISPLAY"))
        XCTAssertEqual(result.nodes[1].attributes["bounds"], "[0,0][12,40]")
        XCTAssertFalse(result.nodes[2].matches("secret"))
        XCTAssertEqual(result.nodes[2].title, "[密码字段]")
    }

    func testRejectsNoNodesMalformedAndEntityDeclarations() {
        for invalid in ["ERROR: could not get idle state", "<hierarchy></hierarchy>",
                        "<hierarchy><node></hierarchy>", "<other><hierarchy><node/></hierarchy></other>",
                        "<!DOCTYPE hierarchy [<!ENTITY x SYSTEM 'file:///etc/hosts'>]><hierarchy><node text='&x;'/></hierarchy>"] {
            XCTAssertThrowsError(try AndroidHierarchy.parse(Data(invalid.utf8)), invalid)
        }
    }

    func testRejectsExcessiveSizeDepthAndCount() {
        let deep = String(repeating: "<node>", count: AndroidHierarchy.maximumDepth + 1)
            + String(repeating: "</node>", count: AndroidHierarchy.maximumDepth + 1)
        let wide = String(repeating: "<node/>", count: AndroidHierarchy.maximumNodes + 1)
        for sample in [Data(repeating: 32, count: AndroidHierarchy.maximumBytes + 1),
                       Data("<hierarchy>\(deep)</hierarchy>".utf8), Data("<hierarchy>\(wide)</hierarchy>".utf8)] {
            XCTAssertThrowsError(try AndroidHierarchy.parse(sample)) { XCTAssertEqual($0 as? CommandError, .outputTooLarge) }
        }
    }

    func testInvokesOnlyTargetedADBWithFixedArguments() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("phone-test-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = dir.appendingPathComponent("adb")
        try """
        #!/bin/sh
        [ "$#" = 6 ] && [ "$1/$2/$3/$4/$5$6" = '-s/192.168.1.5:5555/exec-out/uiautomator/dump/dev/tty' ] || exit 1
        printf '%s' '<hierarchy><node text="Settings"/></hierarchy>'
        """.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let scanner = DeviceScanner(overrides: .init(adb: tool.path))
        let android = Device(platform: .android, serial: "PHONE", name: "Phone", model: nil, systemVersion: nil, connection: .connected, hint: nil, androidTransport: "192.168.1.5:5555")
        let result = try await scanner.inspectAndroidHierarchy(of: android)
        XCTAssertEqual(result.nodes.first?.title, "Settings")
        for (platform, connection): (Platform, Connection) in [(.ios, .connected), (.android, .offline)] {
            let device = Device(platform: platform, serial: "PHONE", name: "Phone", model: nil, systemVersion: nil, connection: connection, hint: nil)
            do {
                _ = try await scanner.inspectAndroidHierarchy(of: device)
                XCTFail("unexpected device accepted: \(device)")
            } catch {
                XCTAssertEqual(error as? CommandError, .failed("请选择已连接并授权的 Android 设备"))
            }
        }
    }
}
