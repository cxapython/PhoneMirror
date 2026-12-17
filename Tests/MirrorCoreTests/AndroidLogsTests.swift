import Foundation
import XCTest
@testable import MirrorCore

final class AndroidLogsTests: XCTestCase {
    func testReadsTargetMainBufferAndBoundsReturnedLines() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("phone-test-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = dir.appendingPathComponent("adb")
        try """
        #!/bin/sh
        [ "$*" = '-s 192.168.1.5:5555 logcat -b main -d -t 500 -v threadtime *:W' ] || exit 7
        printf '%s\\n' '--------- beginning of main'
        for i in $(/usr/bin/jot 501); do printf 'warning %s\\n' "$i"; done
        """.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let scanner = DeviceScanner(overrides: .init(adb: tool.path))
        let device = Device(platform: .android, serial: "UNIT", name: "Phone", model: nil, systemVersion: nil,
                            connection: .connected, hint: nil, androidTransport: "192.168.1.5:5555")
        let result = try await scanner.readAndroidLogs(of: device, level: .warning)
        XCTAssertEqual(result.lines.count, AndroidLogSnapshot.lineLimit)
        XCTAssertEqual(result.lines.first, "warning 2")
        XCTAssertEqual(result.lines.last, "warning 501")
    }

    func testDoesNotRunADBForUnconnectedOrIOSDevices() async {
        let scanner = DeviceScanner(overrides: .init(adb: "/not-an-executable"))
        for (platform, connection): (Platform, Connection) in [(.ios, .connected), (.android, .authorizationRequired)] {
            let device = Device(platform: platform, serial: "UNIT", name: "Phone", model: nil,
                                systemVersion: nil, connection: connection, hint: nil)
            do {
                _ = try await scanner.readAndroidLogs(of: device, level: .info)
                XCTFail("unexpected device accepted")
            } catch {
                XCTAssertEqual(error as? CommandError, .failed("请选择已连接并授权的 Android 设备"))
            }
        }
    }
}
