import Foundation
import XCTest
@testable import MirrorCore

final class AndroidFeaturesTests: XCTestCase {
    private func fixture(_ script: String) throws -> DeviceScanner {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("adb-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        try ("#!/bin/sh\nset -eu\n" + script).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return DeviceScanner(overrides: .init(adb: url.path, ideviceID: "/usr/bin/false"))
    }
    private var phone: Device { DeviceScanner.androidDevices("S12 device 0-1 model:Test")[0] }

    func testUSBPresenceMatchesOnlyAuthorizedSameSerial() async throws {
        for (response, expected) in [("S12 device 1-3", true), ("S12 device usb:1-3", true),
                                     ("S12 unauthorized 1-3", false), ("S13 device 1-3", false),
                                     ("192.0.2.4:5555 device", false)] {
            let scanner = try fixture("[ \"$*\" = 'devices -l' ] && echo '\(response)'")
            let value = await scanner.usbPresence(phone)
            XCTAssertEqual(value, expected)
        }
        let failure = try await fixture("exit 9").usbPresence(phone)
        XCTAssertNil(failure)
    }

    func testValidatedAddressesAndSeparateServiceTypes() {
        for invalid in ["-s", "192.0.2.1:0", "192.0.2.1:65536", "256.0.0.1:123", "::1:123", "192.0.2.1:111; id"] {
            XCTAssertNil(AndroidEndpoint(invalid))
        }
        let mdns = "demo\t_adb-tls-pairing._tcp.\t192.0.2.1:4567\nother _adb-tls-connect._tcp 192.0.2.1:40000"
        XCTAssertEqual(AndroidEndpoint.services(mdns, pairing: true).map { $0.endpoint.port }, [4567])
        XCTAssertEqual(AndroidEndpoint.services(mdns, pairing: false).map { $0.endpoint.port }, [40000])
    }

    func testPairingQRAndCodeViaStdinUseDifferentConnectPort() async throws {
        let qr = AndroidPairing()
        XCTAssertTrue(qr.payload.hasPrefix("WIFI:T:ADB;S:studio-"))
        XCTAssertNotEqual(qr.payload, AndroidPairing().payload)
        let scanner = try fixture("""
        case "$*" in
        'mdns services')
            echo 'unrelated _adb-tls-pairing._tcp. 192.0.2.2:1234'
            echo '\(qr.service) _adb-tls-pairing._tcp. 192.0.2.1:4567'
            echo 'adb-demo _adb-tls-connect._tcp. 192.0.2.1:40000';;
        'pair 192.0.2.1:4567') read -r code; [ "$code" = '\(qr.password)' ] && echo 'Successfully paired';;
        'pair 192.0.2.1:7890') read -r code; [ "$code" = 012345 ] && echo 'Successfully paired';;
        'connect 192.0.2.1:40000') echo 'connected to 192.0.2.1:40000';;
        '-s 192.0.2.1:40000 get-state') echo device;;
        *) exit 9;; esac
        """)
        let scanned = try await scanner.waitForQR(qr)
        let typed = try await scanner.pairAndroid("192.0.2.1:7890", code: "012345")
        XCTAssertEqual(scanned, "已连接 192.0.2.1:40000")
        XCTAssertEqual(scanned, typed)
        do { _ = try await scanner.pairAndroid("192.0.2.1:7890", code: "1"); XCTFail() } catch { XCTAssertTrue(error.localizedDescription.contains("六位")) }
    }

    func testStaleWirelessPortResolvesSameServiceAndChecksState() async throws {
        let scanner = try fixture("""
        case "$*" in
        'mdns services')
            echo 'other _adb-tls-connect._tcp. 192.0.2.2:40002'
            echo 'adb-demo _adb-tls-connect._tcp. 192.0.2.1:40000';;
        'connect 192.0.2.1:40000') echo 'connection refused';;
        'connect 192.0.2.1:41001') echo 'connected to 192.0.2.1:41001';;
        '-s 192.0.2.1:41001 get-state') echo device;;
        *) exit 9;; esac
        """)
        let paired = try XCTUnwrap(AndroidEndpoint("192.0.2.1:4567"))
        let message = try await scanner.connectAfterPairing(paired) { name in
            XCTAssertEqual(name, "adb-demo")
            return 41001
        }
        XCTAssertEqual(message, "已连接 192.0.2.1:41001")
    }

    func testPairingRecognizesVerifiedLivePortInsteadOfStaleAdvertisement() async throws {
        let scanner = try fixture("""
        case "$*" in
        'mdns services') echo 'adb-S12-tag _adb-tls-connect._tcp. 192.0.2.1:40000';;
        'devices -l') echo '192.0.2.1:40001 device'; echo '192.0.2.1:41002 device';;
        '-s 192.0.2.1:40001 shell getprop ro.serialno') echo OTHER;;
        '-s 192.0.2.1:41002 shell getprop ro.serialno') echo S12;;
        *) exit 9;; esac
        """)
        let paired = try XCTUnwrap(AndroidEndpoint("192.0.2.1:4567"))
        let message = try await scanner.connectAfterPairing(paired) { _ in XCTFail(); return nil }
        XCTAssertEqual(message, "已连接 192.0.2.1:41002")
    }

    func testStalePortNeverUsesPairingPortAsConnectPort() async throws {
        let scanner = try fixture("""
        case "$*" in
        'mdns services') echo 'adb-demo _adb-tls-connect._tcp. 192.0.2.1:40000';;
        'connect 192.0.2.1:4567') echo 'connected to 192.0.2.1:4567';;
        '-s 192.0.2.1:4567 get-state') echo device;;
        *) exit 9;; esac
        """)
        let paired = try XCTUnwrap(AndroidEndpoint("192.0.2.1:4567"))
        let message = try await scanner.connectAfterPairing(paired) { _ in 4567 }
        XCTAssertTrue(message.hasPrefix("已配对，但未连上"))
    }

    func testUSBWiFiSwitchVerifiesSerialAndSelectsWireless() async throws {
        let scanner = try fixture("""
        case "$*" in
        '-s S12 shell ip -o -4 addr show wlan0') echo '2: wlan0 inet 192.0.2.4/24 brd 192.0.2.255';;
        '-s S12 tcpip 5555') echo restarting;;
        'connect 192.0.2.4:5555') echo 'already connected to 192.0.2.4:5555';;
        '-s 192.0.2.4:5555 get-state') echo device;;
        '-s 192.0.2.4:5555 shell getprop ro.serialno') echo S12;;
        'devices -l') echo 'S12 device 0-1'; echo '192.0.2.4:5555 device';;
        '-s S12 shell getprop ro.build.version.release') echo 13;;
        '-s 192.0.2.4:5555 shell getprop ro.build.version.release; getprop ro.serialno') echo 13;echo S12;;
        *) exit 9;; esac
        """)
        let result = try await scanner.usbToWiFi(phone)
        XCTAssertTrue(result.contains("已核对设备"))
        let report = await scanner.scan(preferWireless: [phone.serial])
        XCTAssertEqual(report.devices.map(\.adbSerial), ["192.0.2.4:5555"])
        XCTAssertEqual(report.devices.first?.named("测试机").id, phone.id)
    }

    func testConnectionRequiresAuthorizedStateAndSuccess() async throws {
        for body in ["echo 'cannot connect'", "if [ \"$1\" = connect ]; then echo 'connected to 192.0.2.5:5555'; else echo unauthorized; fi"] {
            let scanner = try fixture(body)
            do { _ = try await scanner.connectAndroid("192.0.2.5:5555"); XCTFail() } catch {}
        }
    }

    func testVideoRecommendationAndLimits() throws {
        let list = AndroidEncoder.parse("""
        --video-codec=h265 --video-encoder=c2.soft.hevc (sw)
        --video-codec=h264 --video-encoder=c2.vendor.avc (hw) [vendor]
        --video-codec=h265 --video-encoder=OMX.alias (hw) (alias for c2.vendor.hevc)
        --video-codec=h265 --video-encoder=c2.vendor.hevc (hw)
        --video-codec=vp8 --video-encoder=ignored (hw)
        """)
        XCTAssertEqual(list.map(\.name), ["c2.vendor.hevc", "c2.vendor.avc", "c2.soft.hevc"])
        var p = AndroidVideoSettings()
        p.custom = true; p.codec = .h265; p.maxSize = 1440; p.fps = 48; p.mbps = 12; p.encoder = list[0].name
        XCTAssertEqual(try p.options(), ["video_codec=h265", "max_size=1440", "max_fps=48", "video_bit_rate=12000000", "video_encoder=c2.vendor.hevc"])
        XCTAssertEqual(try JSONDecoder().decode(AndroidVideoSettings.self, from: JSONEncoder().encode(p)), p)
        p.encoder = "name; invalid"; XCTAssertThrowsError(try p.options())
        p.encoder = nil; p.fps = 0; XCTAssertThrowsError(try p.options())
    }

    func testFileListingQuotingAndTraversalRejection() async throws {
        for invalid in ["", ".", "..", "a/b", "a\nb"] { XCTAssertThrowsError(try AndroidFile.path([invalid])) }
        XCTAssertEqual(AndroidFile.quote("I'm here"), "'I'\\''m here'")
        let scanner = try fixture("""
        [ "$1" = '-s' ] && [ "$2" = S12 ] && [ "$3" = shell ] || exit 3
        printf './文件夹\\000\\000./a b.txt\\000./../not-a-file\\000'
        """)
        let result = try await scanner.files(phone, in: [])
        XCTAssertEqual(result.map(\.name), ["文件夹", "a b.txt"])
        XCTAssertEqual(result.map(\.directory), [true, false])
    }

    func testRedmiDiagnosticAndLauncherValidation() async throws {
        let scanner = try fixture("""
        case "$*" in
        *getprop*) echo Xiaomi; echo Redmi;;
        *dumpsys*) echo 'android.permission.INJECT_EVENTS: granted=false';;
        *'am start -W '*'-p com.example.test') echo 'Status: ok';;
        *) exit 8;; esac
        """)
        let report = try await scanner.androidDiagnostics(phone)
        XCTAssertTrue(report.contains("安全设置")); XCTAssertTrue(report.contains("输入事件：未授予"))
        try await scanner.launchAndroid("com.example.test", on: phone)
        do { try await scanner.launchAndroid("bad package", on: phone); XCTFail() } catch MirrorError.protocolError {}
    }

    func testUnverifiedArchiveDoesNotReplaceInstallation() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try Data("bad archive".utf8).write(to: temp)
        XCTAssertThrowsError(try AndroidTools.unpack(temp, to: temp))
        XCTAssertEqual(try Data(contentsOf: temp), Data("bad archive".utf8))
    }
}
