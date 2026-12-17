import Foundation
import XCTest
@testable import MirrorCore
@testable import PhoneMirror

@MainActor
final class DeviceHistoryTests: XCTestCase {
    func testNicknamesAndProfilesStayLocalAndRememberLastAddress() async throws {
        let suite = "PhoneMirrorTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = DeviceModel(defaults: defaults)
        let usb = DeviceScanner.androidDevices("A1 device 0-1 model:Pixel")[0]
        let wifi = Device(platform: .android, serial: "A1", name: "Pixel", model: nil, systemVersion: nil,
                          connection: .connected, hint: nil, androidTransport: "192.0.2.5:5555")
        func report(_ device: Device) -> ScanReport { .init(devices: [device], tools: [], timestamp: Date()) }
        model.remember(report(usb))
        model.nickname(usb, "  工作机  ")
        model.remember(report(wifi))
        model.remember(report(usb))
        XCTAssertEqual(model.history.count, 1)
        XCTAssertEqual(model.history[0].address, "192.0.2.5:5555")
        XCTAssertEqual(model.history[0].nickname, "工作机")
        let reopened = DeviceModel(defaults: defaults)
        XCTAssertEqual(reopened.history, model.history)
        defaults.set(Data([1,2,3]), forKey: "android.video." + usb.id)
        reopened.forget(reopened.history[0])
        XCTAssertTrue(reopened.history.isEmpty)
        XCTAssertNil(defaults.data(forKey: "android.video." + usb.id))
    }

    func testHistoryIsBoundedAndNeverSavesPairingSecrets() async throws {
        let suite = "PhoneMirrorTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = DeviceModel(defaults: defaults)
        for i in 0..<55 {
            let device = DeviceScanner.androidDevices("D\(i) device")[0]
            model.remember(.init(devices: [device], tools: [], timestamp: Date()))
        }
        XCTAssertEqual(model.history.count, 50)
        let data = try XCTUnwrap(defaults.data(forKey: "device.history"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("password"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("pairing"))
    }
}
