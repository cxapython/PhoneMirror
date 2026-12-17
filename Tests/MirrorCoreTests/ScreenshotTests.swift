import Foundation
import ImageIO
import XCTest
@testable import MirrorCore

final class ScreenshotTests: XCTestCase {
    private let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/iZk9HQAAAABJRU5ErkJggg==")!

    func testAndroidScreenshotAndOfflineDevice() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("phone-test-shot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let adb = directory.appendingPathComponent("adb")
        try png.write(to: directory.appendingPathComponent("sample.png"))
        let script = """
        #!/bin/sh
        [ "$*" = '-s A1 exec-out screencap -p' ] || exit 9
        /bin/cat "$(/usr/bin/dirname "$0")/sample.png"
        """
        try script.write(to: adb, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: adb.path)
        let scanner = DeviceScanner(overrides: .init(adb: adb.path))
        let device = try XCTUnwrap(DeviceScanner.androidDevices("A1 device").first)
        let result = try await scanner.captureScreenshot(of: device)
        XCTAssertEqual(result, png)
        let offline = try XCTUnwrap(DeviceScanner.androidDevices("A1 offline").first)
        do {
            _ = try await scanner.captureScreenshot(of: offline)
            XCTFail("Expected offline capture to fail")
        } catch {
            XCTAssertEqual(error.localizedDescription, "设备尚未连接或授权")
        }
    }

    func testIOSScreenshotUsesAnExplicitOutputExtension() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("phone-test-ios-shot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tool = directory.appendingPathComponent("idevicescreenshot")
        try png.write(to: directory.appendingPathComponent("sample.png"))
        let script = """
        #!/bin/sh
        [ "$#" -eq 3 ] && [ "$1" = '-u' ] && [ "$2" = 'IPHONE1' ] || exit 9
        case "$3" in
            *.png) dest="$3" ;;
            *) dest="$3.png" ;;
        esac
        /bin/cp "$(/usr/bin/dirname "$0")/sample.png" "$dest"
        """
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let scanner = DeviceScanner(overrides: .init(ideviceScreenshot: tool.path))
        let device = Device(platform: .ios, serial: "IPHONE1", name: "Test iPhone", model: nil,
                            systemVersion: "15.8.2", connection: .connected, hint: nil)
        let result = try await scanner.captureScreenshot(of: device)
        XCTAssertEqual(result, png)
    }

    func testInvalidImage() {
        XCTAssertThrowsError(try DeviceScanner.normalizeScreenshot(Data("not a screenshot".utf8)))
    }
}
