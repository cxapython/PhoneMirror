import Foundation
import XCTest
@testable import MirrorCore

final class AndroidAppsTests: XCTestCase {
    func testPackagesAreValidatedDeduplicatedAndSorted() {
        let input = "package:org.example.foo\r\nwarn\npackage:android\npackage:org.example.foo\npackage:bad; id\npackage:bad..name\n"
        XCTAssertEqual(AndroidAppPackage.parse(input).map(\.id), ["android", "org.example.foo"])
    }

    func testReadsAndInstallsOnSelectedTransportOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let exe = root.appendingPathComponent("adb")
        let apk = root.appendingPathComponent("Test APK.apk")
        try Data([0x50,0x4b,0x03,0x04]).write(to: apk)
        try """
        #!/bin/sh
        [ "$1" = -s ] && [ "$2" = '10.10.0.1:5555' ] || exit 8
        shift 2
        case "$*" in
        'shell pm list packages -3') printf 'package:org.example.app\\n';;
        'shell pm list packages') printf 'package:android\\npackage:org.example.app\\n';;
        'install -r '* )
            [ "$#" = 3 ] && [ -f "$3" ] || exit 9
            case "$3" in
            *'Test APK.apk') printf 'Performing Incremental Install\\nSuccess\\nInstall command complete in 972 ms\\n';;
            *'unconfirmed.apk') echo 'Install command complete';;
            *) echo 'Success'; echo 'adb: failed to install: INSTALL_FAILED_UPDATE_INCOMPATIBLE' >&2; exit 1;;
            esac ;;
        *) exit 9 ;;
        esac
        """.write(to: exe, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: exe.path)
        let scanner = DeviceScanner(overrides: .init(adb: exe.path))
        let device = Device(platform: .android, serial: "TEST", name: "Test", model: nil, systemVersion: nil,
                            connection: .connected, hint: nil, androidTransport: "10.10.0.1:5555")
        let user = try await scanner.androidApps(on: device)
        let all = try await scanner.androidApps(on: device, includeSystem: true)
        XCTAssertEqual(user.map(\.id), ["org.example.app"])
        XCTAssertEqual(all.map(\.id), ["android", "org.example.app"])
        try await scanner.installAndroidAPK(apk, on: device)
        let conflict = root.appendingPathComponent("conflict.apk")
        try FileManager.default.copyItem(at: apk, to: conflict)
        do {
            try await scanner.installAndroidAPK(conflict, on: device)
            XCTFail("must not report a rejected install as success")
        } catch { XCTAssertTrue(error.localizedDescription.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE")) }
        let unconfirmed = root.appendingPathComponent("unconfirmed.apk")
        try FileManager.default.copyItem(at: apk, to: unconfirmed)
        do {
            try await scanner.installAndroidAPK(unconfirmed, on: device)
            XCTFail("must require an explicit device success marker")
        } catch { XCTAssertTrue(error.localizedDescription.contains("没有确认安装成功")) }
        try Data("not an APK".utf8).write(to: apk)
        do {
            try await scanner.installAndroidAPK(apk, on: device)
            XCTFail("must reject non-APK files before calling adb")
        } catch { XCTAssertTrue(error.localizedDescription.contains("APK 容器")) }
    }
}
