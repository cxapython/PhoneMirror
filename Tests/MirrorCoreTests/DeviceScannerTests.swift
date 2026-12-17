import Foundation
import XCTest
@testable import MirrorCore

final class DeviceScannerTests: XCTestCase {
    func testAndroidModelsAndConnectionStates() {
        let devices = DeviceScanner.androidDevices("""
        * daemon started successfully
        List of devices attached
        A1 device 0-1 product:RMX3350 model:RMX3350 device:RE5469 transport_id:1
        B2 unauthorized usb:1-2 transport_id:2
        C3 offline
        D4 recovery
        E5 no permissions (user in plugdev group)
        192.168.0.10:5555 device model:Pixel_7
        [::1]:5555 device model:Pixel_8
        A1 device model:duplicate
        garbage ???
        """)
        XCTAssertEqual(devices.count, 7)
        let bySerial = Dictionary(uniqueKeysWithValues: devices.map { ($0.serial, $0) })
        XCTAssertEqual(bySerial["A1"]?.name, "RMX3350")
        XCTAssertEqual(bySerial["A1"]?.connection, .connected)
        XCTAssertEqual(bySerial["B2"]?.connection, .authorizationRequired)
        XCTAssertEqual(bySerial["C3"]?.connection, .offline)
        XCTAssertEqual(bySerial["D4"]?.connection, .unavailable)
        XCTAssertEqual(bySerial["E5"]?.connection, .unavailable)
        XCTAssertEqual(bySerial["192.168.0.10:5555"]?.name, "Pixel 7")
        XCTAssertEqual(bySerial["[::1]:5555"]?.name, "Pixel 8")
    }

    func testIOSIdentifiersAndMetadata() {
        let id = "00008110-000C31A12340001E"
        XCTAssertEqual(DeviceScanner.iosIdentifiers("\(id)\r\ninvalid\n\(id)\n"), [id])
        let connected = DeviceScanner.iosDevice(id: id, properties: ["DeviceName": "测试 iPhone", "ProductVersion": "18.1", "ProductType": "iPhone14,5"], fallback: .unavailable)
        XCTAssertEqual(connected.name, "测试 iPhone")
        XCTAssertEqual(connected.model, "iPhone14,5")
        XCTAssertEqual(connected.systemVersion, "18.1")
        XCTAssertEqual(connected.connection, .connected)
        XCTAssertEqual(DeviceScanner.iosDevice(id: id, properties: [:], fallback: .authorizationRequired).connection, .authorizationRequired)
    }

    func testScansAndUnplugWithFixtureTools() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let adb = try script(in: dir, name: "adb", body: """
        if [ "$*" = '-s A1 shell getprop ro.build.version.release' ]; then echo 15; exit 0; fi
        [ "$*" = 'devices -l' ] || exit 10
        printf 'List of devices attached\\nA1 device model:Pixel_7\\n'
        """)
        let list = try script(in: dir, name: "idevice_id", body: """
        [ "$*" = '-l' ] || exit 10
        printf '00008110-000C31A12340001E\\n'
        """)
        let info = try script(in: dir, name: "ideviceinfo", body: """
        [ "$*" = '-u 00008110-000C31A12340001E -s -x' ] || exit 10
        /bin/cat <<'PLIST'
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>DeviceName</key><string>测试 iPhone</string><key>ProductType</key><string>iPhone14,5</string><key>ProductVersion</key><string>18.1</string></dict></plist>
        PLIST
        """)
        let scanner = DeviceScanner(overrides: .init(adb: adb, ideviceID: list, ideviceInfo: info))
        let first = await scanner.scan()
        XCTAssertEqual(first.devices.map(\.name), ["Pixel 7", "测试 iPhone"])
        XCTAssertEqual(first.devices.compactMap(\.systemVersion), ["15", "18.1"])
        XCTAssertTrue(first.tools.allSatisfy { $0.failure == nil })
        _ = try script(in: dir, name: "ideviceinfo", body: "echo 'device locked' >&2; exit 9")
        let locked = await scanner.scan()
        XCTAssertEqual(locked.devices.last?.connection, .authorizationRequired)
        _ = try script(in: dir, name: "idevice_id", body: "exit 0")
        let unplugged = await scanner.scan()
        XCTAssertEqual(unplugged.devices.map(\.name), ["Pixel 7"])
        _ = try script(in: dir, name: "adb", body: "echo 'cannot start adb' >&2; exit 9")
        let failed = await scanner.scan()
        XCTAssertTrue(failed.devices.isEmpty)
        XCTAssertEqual(failed.tools.first?.failure, "cannot start adb")
        XCTAssertNil(failed.tools.last?.failure)
    }

    func testConsolidatesVerifiedWirelessAndUSBTransports() async throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = "/nonexistent/phone-test-tool"
        for connected in [true, false] {
            let adb = try script(in: dir, name: "adb", body: """
            case "$*" in
            'devices -l') printf '%s\\n' 'A1 \(connected ? "device" : "offline") model:Pixel' '10.1.0.2:5555 device model:Pixel' 'adb-A1-other._adb-tls-connect._tcp. device model:Pixel' '10.1.0.3:5555 device model:Pixel' ;;
            '-s A1 shell getprop ro.build.version.release') echo 14 ;;
            '-s 10.1.0.2:5555 shell getprop ro.build.version.release; getprop ro.serialno'|'-s adb-A1-other._adb-tls-connect._tcp. shell getprop ro.build.version.release; getprop ro.serialno') printf '14\\nA1\\n' ;;
            '-s 10.1.0.3:5555 shell getprop ro.build.version.release; getprop ro.serialno') printf '\\nunknown\\n' ;;
            *) exit 3 ;;
            esac
            """)
            let result = await DeviceScanner(overrides: .init(adb: adb, ideviceID: missing)).scan()
            XCTAssertEqual(result.devices.map(\.serial), ["10.1.0.3:5555", "A1"])
            XCTAssertNil(result.devices.first?.systemVersion)
            XCTAssertEqual(result.devices.last?.systemVersion, "14")
            XCTAssertEqual(result.devices.last?.adbSerial, connected ? "A1" : "10.1.0.2:5555")
            XCTAssertEqual(result.devices.last?.connection, .connected)
        }
    }

    func testMissingToolsAndExplicitInvalidOverride() async {
        let missing = "/nonexistent/phone-test-tool"
        let report = await DeviceScanner(overrides: .init(adb: missing, ideviceID: missing)).scan()
        XCTAssertTrue(report.devices.isEmpty)
        XCTAssertEqual(report.tools.map(\.platform), [.android, .ios])
        XCTAssertTrue(report.tools.allSatisfy { $0.failure?.contains("不可执行") == true })
    }

    func testCommandTimeoutTerminatesProcess() throws {
        XCTAssertThrowsError(try Command.run("/bin/sleep", ["10"], timeout: 0.1)) {
            XCTAssertEqual($0 as? CommandError, .timeout)
        }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("phone-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func script(in dir: URL, name: String, body: String) throws -> String {
        let path = dir.appendingPathComponent(name)
        try ("#!/bin/sh\n" + body + "\n").write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        return path.path
    }
}
