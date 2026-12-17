import Foundation
import XCTest
@testable import MirrorCore

final class IOSDeviceToolsTests: XCTestCase {
    private let serial = "00008030-000000000000002E"

    private func device(platform: Platform = .ios, connection: Connection = .connected) -> Device {
        Device(platform: platform, serial: serial, name: "Test", model: nil, systemVersion: nil,
               connection: connection, hint: nil)
    }

    func testMirrorMatchesOnlySelectedDeviceAndRejectsOtherPlatforms() {
        XCTAssertTrue(IOSMirrorSession.matches(serial.lowercased(), serial: serial))
        XCTAssertFalse(IOSMirrorSession.matches("BuiltInCamera", serial: serial))
        XCTAssertFalse(IOSMirrorSession.matches(serial + "-other", serial: serial))
        XCTAssertFalse(IOSMirrorSession.matches("", serial: ""))
        XCTAssertThrowsError(try IOSMirrorSession.start(device: device(platform: .android)) { _ in })
        XCTAssertThrowsError(try IOSMirrorSession.start(device: device(connection: .offline)) { _ in })
    }

    func testIOSAppsQueriesOnlySelectedDeviceAndReturnsDisplayMetadata() async throws {
        let tool = try executable("""
            [ "$1 $2 $3 $4 $5" = '-u \(serial) list --all --xml' ] || exit 9
            [ "$6 $7 $8 $9 ${10} ${11} ${12} ${13} ${14} ${15}" = '-a CFBundleIdentifier -a CFBundleDisplayName -a CFBundleName -a CFBundleShortVersionString -a CFBundleVersion' ] || exit 8
            cat <<'PLIST'
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><array>
            <dict><key>CFBundleIdentifier</key><string>com.example.z</string></dict>
            <dict><key>CFBundleIdentifier</key><string>com.example.alpha</string><key>CFBundleDisplayName</key><string> Alpha </string>
            <key>CFBundleName</key><string>Fallback</string><key>CFBundleShortVersionString</key><string>1.2</string>
            <key>CFBundleVersion</key><string>42</string></dict>
            <dict><key>CFBundleIdentifier</key><string>../../invalid</string></dict>
            </array></plist>
            PLIST
            """)
        defer { try? FileManager.default.removeItem(at: tool) }
        let apps = try await DeviceScanner(overrides: .init(ideviceInstaller: tool.path)).iosApps(on: device(), includeSystem: true)
        XCTAssertEqual(apps.map(\.id), ["com.example.alpha", "com.example.z"])
        XCTAssertEqual(apps[0], .init(id: "com.example.alpha", name: "Alpha", version: "1.2", build: "42"))
        XCTAssertEqual(apps[1].name, apps[1].id)
        XCTAssertThrowsError(try IOSAppPackage.parse(Data("invalid".utf8)))
    }

    func testLiveContainerPassesFilenameAndDeviceAsArgumentsAndRequiresHandoff() {
        let file = URL(fileURLWithPath: "/tmp/测试 $(touch example).ipa")
        XCTAssertEqual(DeviceScanner.liveContainerArguments(file, serial: serial),
                       ["-lic", "apps install \"$1\" --udid \"$2\"", "_", file.path, serial])
        XCTAssertNoThrow(try DeviceScanner.checkLiveContainerResult(.init(status: 0,
            stdout: Data("已打开 LiveContainer 的 IPA 安装流程；如有提示，请在手机确认替换/安装。".utf8), stderr: "")))
        XCTAssertThrowsError(try DeviceScanner.checkLiveContainerResult(.init(status: 0, stdout: Data("已上传".utf8), stderr: "")))
        XCTAssertThrowsError(try DeviceScanner.checkLiveContainerResult(.init(status: 127, stdout: Data(), stderr: "command not found: apps")))
    }

    func testIOSLogsFilterAndBoundAreAppliedAfterSampling() {
        let logs = ["[connected:\(serial)]", "Dec 14 11:33:33.7 Foo[69] <Debug>: message <Error>: text",
                    "Dec 14 11:33:33 Bar[71] <Notice>: info", "Dec 14 11:33:33 Bar[71] <Warning>: caution",
                    "Dec 14 11:33:33 Bar[71] <Fault>: failed"]
        let text = logs.joined(separator: "\n")
        XCTAssertEqual(DeviceScanner.filterIOSLogs(text, level: .verbose), Array(logs.dropFirst()))
        XCTAssertEqual(DeviceScanner.filterIOSLogs(text, level: .info), Array(logs.suffix(3)))
        XCTAssertEqual(DeviceScanner.filterIOSLogs(text, level: .warning), Array(logs.suffix(2)))
        XCTAssertEqual(DeviceScanner.filterIOSLogs(text, level: .error), Array(logs.suffix(1)))
        XCTAssertEqual(DeviceScanner.filterIOSLogs(String(repeating: logs[4] + "\n", count: 501), level: .error).count, 500)
    }

    func testIOSLogToolUsesRequestedUDIDAndDetectsDisconnect() async throws {
        let tool = try executable("""
            [ "$*" = '-u \(serial) -x --no-colors' ] || exit 9
            echo '[connected:\(serial)]'
            echo '[disconnected:\(serial)]'
            """)
        defer { try? FileManager.default.removeItem(at: tool) }
        do {
            _ = try await DeviceScanner(overrides: .init(ideviceSyslog: tool.path)).readIOSLogs(of: device(), level: .verbose)
            XCTFail("disconnect was treated as a successful sample")
        } catch {
            XCTAssertEqual(error as? CommandError, .failed("读取日志时 iPhone 已断开。"))
        }
    }

    func testSamplingPreservesCurrentOutputWhileOrdinaryTimeoutStillFails() throws {
        let arguments = ["-c", "echo sample; exec /bin/sleep 5"]
        let output = try Command.run("/bin/sh", arguments, timeout: 1.25, sampleUntilDeadline: true).requireSuccess()
        XCTAssertTrue(output.reachedSampleDeadline)
        XCTAssertEqual(output.text, "sample\n")
        XCTAssertThrowsError(try Command.run("/bin/sh", arguments, timeout: 0.2)) {
            XCTAssertEqual($0 as? CommandError, .timeout)
        }
    }

    private func executable(_ script: String) throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("phone-test-\(UUID())")
        try ("#!/bin/sh\n" + script + "\n").write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        return path
    }
}
