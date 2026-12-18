import XCTest
@testable import MirrorCore

final class IOSControlIntegrationTests: XCTestCase {
    private func fixture(_ script: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let tool = dir.appendingPathComponent("fixture")
        try ("#!/bin/sh\n" + script).write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        return tool
    }

    func testVerifiedDeveloperImageDownload() async throws {
        guard ProcessInfo.processInfo.environment["PHONEMIRROR_TEST_DDI_DOWNLOAD"] == "1" else {
            throw XCTSkip("Set PHONEMIRROR_TEST_DDI_DOWNLOAD=1 for the network and built helper check.")
        }
        let helper = try IOSHIDControl.executable()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try await IOSDeveloperImage.fetch(helper: helper, cacheRoot: root)
        XCTAssertTrue(try IOSDeveloperImage.verify(folder: folder, helper: helper))
        let file = folder.appendingPathComponent("Image.dmg.cryptex_info")
        var data = try Data(contentsOf: file)
        data[0] ^= 1
        try data.write(to: file)
        XCTAssertFalse(try IOSDeveloperImage.verify(folder: folder, helper: helper))
    }

    func testOnlyOfferDDIRepairOnSupportedMountAndNeverInstallOnCheck() throws {
        let tool = try fixture("""
        test "$2" = selected || exit 1
        case "$1" in
            --ddi-info) echo LEGACY_17C529;;
            --prepare-ddi) echo unexpected > "$0.changed"; exit 1;;
            *) exit 1;;
        esac
        """)
        XCTAssertEqual(try IOSDeveloperImage.inspect(serial: "selected", helper: tool), .legacy)
        XCTAssertThrowsError(try IOSDeveloperImage.empty.mount(serial: "selected", folder: tool, helper: tool))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tool.path + ".changed"))
        let other = try fixture("echo OTHER")
        XCTAssertThrowsError(try IOSDeveloperImage.inspect(serial: "selected", helper: other))
    }

    func testDDISignatureFailureDoesNotReportSuccess() throws {
        let failures = [
            "DDI_TSS_TLS": "安全连接", "DDI_TSS_NETWORK": "无法连接", "DDI_TSS_TIMEOUT": "超时",
            "DDI_TSS_HTTP": "HTTP", "DDI_TSS_FORMAT": "解析", "DDI_TSS_REJECTED": "拒绝",
            "DDI_TSS_CLIENT": "curl", "DDI_TSS_REQUEST": "生成", "DDI_TSS_TICKET": "有效",
        ]
        for (code, detail) in failures {
            let tool = try fixture("""
            case "$1" in
                --ddi-info) echo LEGACY_17C529;;
                --prepare-ddi) test "$4" = LEGACY_17C529 || exit 2; echo \(code); exit 1;;
                *) exit 2;;
            esac
            """)
            XCTAssertThrowsError(try IOSDeveloperImage.legacy.mount(serial: "selected", folder: tool, helper: tool)) { error in
                XCTAssertTrue(error.localizedDescription.contains(detail), code)
                XCTAssertTrue(error.localizedDescription.contains("未卸载原镜像"), code)
            }
        }
        let empty = try fixture("if [ \"$1\" = --ddi-info ]; then echo EMPTY; else echo DDI_TSS_TLS; exit 1; fi")
        XCTAssertThrowsError(try IOSDeveloperImage.empty.mount(serial: "selected", folder: empty, helper: empty)) { error in
            XCTAssertTrue(error.localizedDescription.contains("未挂载新镜像"))
        }
    }

    func testMountFailureRechecksDeviceWithoutRetryingInstall() throws {
        for (code, observed, message) in [
            ("DDI_MOUNT_ARGUMENT", "EMPTY", "EINVAL"),
            ("DDI_MOUNT_TRANSPORT", "EMPTY", "当前未挂载"),
            ("DDI_MOUNT_REJECTED", "LEGACY_17C529", "仍挂载 17C529"),
            ("TIMEOUT", "OTHER", "检测到其他镜像"),
            ("DISCONNECTED", "USB", "无法读取挂载状态"),
            ("DDI_MOUNT_REPLY", "CURRENT_27B52", "")
        ] {
            let tool = try fixture("""
            test "$2" = selected || exit 2
            echo "$1" >> "$0.calls"
            case "$1" in
                --ddi-info)
                    if [ ! -f "$0.started" ]; then echo EMPTY; exit 0; fi
                    echo \(observed); test \(observed) != USB;;
                --prepare-ddi)
                    test "$4" = EMPTY || exit 2
                    touch "$0.started"; echo \(code); exit 1;;
                *) exit 2;;
            esac
            """)
            let result = Result { try IOSDeveloperImage.empty.mount(serial: "selected", folder: tool, helper: tool) }
            if observed == "CURRENT_27B52" {
                XCTAssertNoThrow(try result.get())
            } else {
                XCTAssertThrowsError(try result.get()) { error in
                    XCTAssertTrue(error.localizedDescription.contains(message), error.localizedDescription)
                }
            }
            let calls = try String(contentsOfFile: tool.path + ".calls", encoding: .utf8)
            XCTAssertEqual(calls, "--ddi-info\n--prepare-ddi\n--ddi-info\n")
        }
    }

    func testContactEncoding() {
        let both = [CGPoint(x: 0.5, y: 1), CGPoint(x: 0, y: 0.25)]
        XCTAssertEqual(IOSHIDControl.record(both), Data([2, 0, 128, 255, 255, 0, 0, 0, 64]))
        XCTAssertEqual(IOSHIDControl.record([]), Data(count: 9))
        XCTAssertNil(IOSHIDControl.record(both + [.zero]))
        XCTAssertNil(IOSHIDControl.record([CGPoint(x: CGFloat.nan, y: 0)]))
        XCTAssertNil(IOSHIDControl.record([CGPoint(x: -0.1, y: 0)]))
    }

    @MainActor func testClipboardReplyAfterReadyUsesSeparateBinaryChannel() async throws {
        let tool = try fixture(#"""
        echo READY
        /bin/dd bs=1 count=9 of="$0.frames" 2>/dev/null
        printf 'C'
        echo 'ORIENTATION LEFT' >&2
        printf 'P\010\000中\n🍎'
        exec /bin/cat >> "$0.frames"
        """#)
        let hid = IOSHIDControl()
        let got = expectation(description: "framed reply")
        let orientation = expectation(description: "independent event")
        hid.onEvent = { event in if event == .orientation(.portLeft) { orientation.fulfill() } }
        try await hid.start(helper: tool, serial: "fixture") {}
        XCTAssertTrue(hid.readClipboard(.copy) { result in
            XCTAssertEqual(result, .text("中\n🍎"))
            got.fulfill()
        })
        XCTAssertFalse(hid.readClipboard(.cut) { _ in XCTFail("concurrent read") })
        await fulfillment(of: [got, orientation], timeout: 3)
        XCTAssertTrue(hid.selectAll())
        await hid.disconnect()
        XCTAssertFalse(hid.readClipboard(.current) { _ in XCTFail("disconnected") })
        let data = try Data(contentsOf: URL(fileURLWithPath: tool.path + ".frames"))
        XCTAssertEqual(data, Data([0x35,1]) + Data(count: 7) + Data([0x36]) + Data(count: 8))
    }

    func testHIDEventFraming() {
        var parser = IOSHIDEventReader()
        XCTAssertEqual(parser.read(Data("ORIENTATION L".utf8)), [])
        XCTAssertEqual(parser.read(Data("EFT\nnoise\nORIENTATION RIGHT\nDIMMED\n".utf8)),
                       [.orientation(.portLeft), .orientation(.portRight), .dimmed(true)])
        XCTAssertEqual(parser.read(Data(repeating: 65, count: 8000)), [])
        XCTAssertEqual(parser.read(Data("CLIP_READY\nKEYBOARD_ERROR\nCLIP_ERROR\nBRIGHTENED\n".utf8)),
                       [.keyboardError, .clipboardError, .dimmed(false)])
    }

    @MainActor func testHIDStatusDoesNotInterfereWithReady() async throws {
        let tool = try fixture("""
        echo 'ORIENTATION LEFT' >&2
        echo READY
        echo 'ORIENTATION RIGHT' >&2
        exec /bin/cat >/dev/null
        """)
        let controller = IOSHIDControl()
        let done = expectation(description: "orientation updates")
        var received = [IOSHIDEvent]()
        controller.onEvent = { event in
            received.append(event)
            if received.count == 2 { done.fulfill() }
        }
        try await controller.start(helper: tool, serial: "selected") {}
        await fulfillment(of: [done], timeout: 2)
        await controller.disconnect()
        XCTAssertEqual(received, [.orientation(.portLeft), .orientation(.portRight)])
    }

    func testHIDLandscapeMapping() {
        let wide = CGSize(width: 2556, height: 1179)
        let tall = CGSize(width: 1179, height: 2556)
        let right = IOSHIDOrientation(frame: wide, portOnRight: true)
        let left = IOSHIDOrientation(frame: wide, portOnRight: false)
        let corners = [CGPoint.zero, CGPoint(x: 1, y: 0), CGPoint(x: 1, y: 1), CGPoint(x: 0, y: 1)]
        XCTAssertEqual(corners.map(right.digitizerPoint), [corners[1], corners[2], corners[3], corners[0]])
        XCTAssertEqual(corners.map(left.digitizerPoint), [corners[3], corners[0], corners[1], corners[2]])
        for side in [true, false] {
            let portrait = IOSHIDOrientation(frame: tall, portOnRight: side)
            XCTAssertEqual(corners.map(portrait.digitizerPoint), corners)
        }
        let contacts = [CGPoint(x: 0.25, y: 0.5), CGPoint(x: 0.75, y: 0.5)]
        XCTAssertEqual(IOSHIDControl.record(contacts, orientation: right), Data([2, 0,128, 0,64, 0,128, 255,191]))
        XCTAssertEqual(IOSHIDControl.record(contacts, orientation: left), Data([2, 0,128, 255,191, 0,128, 0,64]))
        XCTAssertNil(IOSHIDControl.record([CGPoint(x: 0, y: -0.01)], orientation: right))
    }

    @MainActor func testHIDRotationReleasesTouchesWithoutReconnecting() async throws {
        let tool = try fixture("""
        echo READY
        exec /bin/cat > "$0.events"
        """)
        let controller = IOSHIDControl()
        try await controller.start(helper: tool, serial: "selected") { XCTFail("unexpected termination") }
        let point = CGPoint(x: 0.25, y: 0.5)
        let held = try XCTUnwrap(controller.beginPointer(at: point))
        controller.orientation = .portRight
        held.end(at: .zero)
        let drag = try XCTUnwrap(controller.beginPointer(at: point))
        let end = CGPoint(x: 0.75, y: 0.5)
        drag.end(at: end)
        try await Task.sleep(for: .milliseconds(65))
        let pinch = try XCTUnwrap(MirrorGesture.pinch(at: point, amount: 0.25))
        controller.perform(pinch)
        controller.orientation = .portLeft
        XCTAssertNotNil(controller.beginPointer(at: point))
        controller.orientation = .portrait
        XCTAssertNotNil(controller.beginPointer(at: point))
        await controller.disconnect()
        let data = try Data(contentsOf: URL(fileURLWithPath: tool.path + ".events"))
        var expected = Data()
        for (points, direction): ([CGPoint], IOSHIDOrientation) in [
            ([point], .portrait), ([], .portrait), ([point], .portRight), ([end], .portRight), ([], .portRight),
            (pinch.steps[0].points, .portRight), ([], .portRight), ([point], .portLeft), ([], .portLeft),
            ([point], .portrait), ([], .portrait)
        ] {
            expected.append(try XCTUnwrap(IOSHIDControl.record(points, orientation: direction)))
        }
        XCTAssertEqual(data, expected)
    }

    @MainActor func testHIDHelperAndContactLifecycle() async throws {
        let tool = try fixture("""
        test "$1" = --control && test "$2" = selected || exit 2
        echo READY
        exec /bin/cat > "$0.events"
        """)
        let controller = IOSHIDControl()
        try await controller.start(helper: tool, serial: "selected") { XCTFail("unexpected termination") }
        let pointer = try XCTUnwrap(controller.beginPointer(at: .zero))
        let target = CGPoint(x: 0.5, y: 1)
        pointer.end(at: target)
        try await Task.sleep(for: .milliseconds(65))
        let pinch = try XCTUnwrap(MirrorGesture.pinch(at: target, amount: 0.25))
        controller.perform(pinch)
        try await Task.sleep(for: .milliseconds(55))
        controller.cancelInput()
        XCTAssertNotNil(controller.beginPointer(at: target))
        await controller.disconnect()
        let data = try Data(contentsOf: URL(fileURLWithPath: tool.path + ".events"))
        XCTAssertEqual(data.count % 9, 0)
        let records = stride(from: 0, to: data.count, by: 9).map { data.subdata(in: $0..<$0 + 9) }
        let counts = records.map { $0[0] }
        XCTAssertEqual(Array(counts.prefix(4)), [1,1,0,2])
        XCTAssertEqual(Array(counts.suffix(3)), [0,1,0])
        XCTAssertGreaterThan(counts.filter { $0 == 2 }.count, 1)
    }

    @MainActor func testGamePipeAndRotationReturnToRegularHID() async throws {
        let tool = try fixture("""
        echo READY
        exec /bin/cat > "$0.events"
        """)
        let controller = IOSHIDControl()
        try await controller.start(helper: tool, serial: "selected") { XCTFail("unexpected termination") }
        controller.orientation = .portRight
        var engine = HIDGameInput(layout: HIDGameLayout(), picture: CGSize(width: 1800, height: 900))
        var expected = Data()
        let frames = engine.key(.w, down: true) + engine.key(.e, down: true) + engine.key(.w, down: false)
        for frame in frames {
            XCTAssertTrue(controller.sendGameFrame(frame))
            expected.append(try XCTUnwrap(IOSHIDControl.gameRecord(frame, orientation: .portRight)))
        }
        XCTAssertNil(controller.beginPointer(at: .zero))
        controller.orientation = .portrait
        expected.append(Data(count: 9))
        XCTAssertNotNil(controller.beginPointer(at: .zero))
        XCTAssertFalse(controller.sendGameFrame(frames[0]))
        expected.append(try XCTUnwrap(IOSHIDControl.record([.zero])))
        await controller.disconnect()
        expected.append(Data(count: 9))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: tool.path + ".events")), expected)
    }

    func testHIDStreamConflictDetailsAndUnknownOwners() throws {
        let id = UUID()
        let hash = String(repeating: "a", count: 64)
        func conflict(_ message: String) -> IOSHIDStreamConflict? {
            IOSHIDStreamConflict(message, serial: "selected", recent: [id.uuidString], changed: false)
        }
        let ours = try XCTUnwrap(conflict("BUSY \(hash) 1 1 2538 \(id.uuidString.lowercased())"))
        XCTAssertTrue(ours.previousSession)
        XCTAssertTrue(ours.localizedDescription.contains("42 分 18 秒"))
        XCTAssertFalse(ours.localizedDescription.contains(hash))
        let mixed = try XCTUnwrap(conflict("BUSY \(hash) 2 1 - -"))
        XCTAssertFalse(mixed.previousSession)
        XCTAssertTrue(mixed.localizedDescription.contains("时长未知"))
        XCTAssertNil(conflict("BUSY"))
        XCTAssertNil(conflict("BUSY bad 1 1 4 -"))
        XCTAssertNil(conflict("BUSY \(hash) 0 0 1 -"))
        XCTAssertNil(conflict("BUSY \(hash) 2 1 -5 -"))
    }

    @MainActor func testHIDReleaseRequiresSameDeviceAndExplicitConfirmation() async throws {
        let hash = String(repeating: "b", count: 64)
        let tool = try fixture("""
        test "$2" = selected || exit 2
        if [ "$1" = --control ]; then
            echo 'BUSY \(hash) 1 1 2538 -'
            exit 1
        fi
        test "$1" = --release-and-control && test "$3" = '\(hash)' || exit 2
        echo released > "$0.release"
        echo READY
        cat >/dev/null
        """)
        let mark = tool.path + ".release"
        var observed: IOSHIDStreamConflict?
        do {
            try await IOSHIDControl().start(helper: tool, serial: "selected") { XCTFail("not connected") }
            XCTFail("busy is not ready")
        } catch let conflict as IOSHIDStreamConflict { observed = conflict }
        let confirmed = try XCTUnwrap(observed)
        do {
            try await IOSHIDControl().start(helper: tool, serial: "other", releasing: confirmed) {}
            XCTFail("must not release another phone")
        } catch { XCTAssertTrue(error.localizedDescription.contains("会话标识")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: mark))
        let controller = IOSHIDControl()
        try await controller.start(helper: tool, serial: "selected", releasing: confirmed) { XCTFail("unexpected exit") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: mark))
        await controller.disconnect()
    }

    @MainActor func testWiFiVideoReleaseReusesTransportAndRequiresFreshConsent() async throws {
        let old = String(repeating: "a", count: 64)
        let new = String(repeating: "b", count: 64)
        let tool = try fixture("""
        test "$1" = --wifi-mirror && test "$2" = selected || exit 2
        shift 2
        if [ "$1" = --release ]; then
            test "$2" = '\(old)' || exit 2
            shift 2
            hash='\(new)'
            touch "$0.release"
        else
            hash='\(old)'
        fi
        test "$#" = 4 && test "$1" = 12 && test "$2" = '192.0.2.1:1234' &&
            test "$3" = 'identifier' && test "$4" = 'tag' || exit 2
        echo "BUSY $hash 1 1 42 -"
        exit 1
        """)
        let options = ["12", "192.0.2.1:1234", "identifier", "tag"]
        let mark = tool.path + ".release"
        var observed: IOSHIDStreamConflict?
        do {
            try await IOSHIDControl().start(helper: tool, serial: "selected", video: { _ in }, videoOptions: options) {}
            XCTFail("retry must not release streams")
        } catch let conflict as IOSHIDStreamConflict { observed = conflict }
        XCTAssertFalse(FileManager.default.fileExists(atPath: mark))
        let confirmed = try XCTUnwrap(observed)
        XCTAssertFalse(confirmed.changed)
        do {
            try await IOSHIDControl().start(helper: tool, serial: "other", releasing: confirmed,
                                            video: { _ in }, videoOptions: options) {}
            XCTFail("must not release another phone")
        } catch { XCTAssertTrue(error.localizedDescription.contains("会话标识")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: mark))
        do {
            try await IOSHIDControl().start(helper: tool, serial: "selected", releasing: confirmed,
                                            video: { _ in }, videoOptions: options) {}
            XCTFail("changed session must be confirmed again")
        } catch let conflict as IOSHIDStreamConflict {
            XCTAssertTrue(conflict.changed)
            XCTAssertEqual(conflict.fingerprint, new)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: mark))
    }

    @MainActor func testHIDRecognizesPreviousReadySession() async throws {
        let key = "mirror.hid.recentSessionIDs"
        let saved = UserDefaults.standard.stringArray(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        let id = UUID().uuidString.lowercased()
        let tool = try fixture("echo 'READY \(id)'; cat >/dev/null")
        let controller = IOSHIDControl()
        try await controller.start(helper: tool, serial: "selected") { XCTFail("unexpected exit") }
        await controller.disconnect()
        let hash = String(repeating: "c", count: 64)
        let occupied = try fixture("echo 'BUSY \(hash) 1 1 12 \(id)'; exit 1")
        do {
            try await IOSHIDControl().start(helper: occupied, serial: "selected") {}
            XCTFail("existing stream must not be taken over automatically")
        } catch let conflict as IOSHIDStreamConflict {
            XCTAssertTrue(conflict.previousSession)
        }
    }

    @MainActor func testHIDCancellationClosesInputForCleanup() async throws {
        let tool = try fixture("touch \"$0.started\"; cat >/dev/null; touch \"$0.cleaned\"")
        let attempt = Task { try await IOSHIDControl().start(helper: tool, serial: "selected") {} }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: tool.path + ".started") { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        attempt.cancel()
        do { try await attempt.value; XCTFail("expected cancellation") } catch is CancellationError {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: tool.path + ".cleaned"))
    }

    @MainActor func testChangedSessionNeedsNewConsent() async throws {
        let old = String(repeating: "a", count: 64)
        let new = String(repeating: "b", count: 64)
        let confirmed = try XCTUnwrap(IOSHIDStreamConflict("BUSY \(old) 1 1 10 -", serial: "selected", recent: [], changed: false))
        let tool = try fixture("echo 'BUSY \(new) 0 1 1 -'; exit 1")
        do {
            try await IOSHIDControl().start(helper: tool, serial: "selected", releasing: confirmed) {}
            XCTFail("session changed")
        } catch let conflict as IOSHIDStreamConflict {
            XCTAssertTrue(conflict.changed)
            XCTAssertEqual(conflict.fingerprint, new)
            XCTAssertTrue(conflict.localizedDescription.contains("重新确认"))
        }
    }

    @MainActor func testMissingServicesDoNotEnableControl() async throws {
        let tool = try fixture("echo NO_SERVICES; exit 1")
        let controller = IOSHIDControl()
        do {
            try await controller.start(helper: tool, serial: "selected") { XCTFail("never connected") }
            XCTFail("missing services must not enable control")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("DisplayService 和 UniversalHID"))
        }
        XCTAssertNil(controller.beginPointer(at: .zero))
    }

    @MainActor func testLocalAirPlayObservation() async throws {
        let receiver = AirPlayReceiver.shared
        receiver.observe()
        defer { receiver.stopObserving() }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertFalse(receiver.discoveryFailed)
        print("AirPlay services on this Mac: \(receiver.services.count)")
    }

    @MainActor func testOptionalWindowUsesIsolatedConfigAndCleansUp() async throws {
        let tool = try fixture("""
        if test "$3" = -h; then echo '-rc -key -reg -pin -nh'; exit 0; fi
        test "$1" = -rc && test "$3" = -n && test "$5" = -nh || exit 2
        echo "$2" > "$0.path"
        exec /bin/sleep 30
        """)
        let receiver = AirPlayReceiver()
        await receiver.startWindow(executable: tool.path)
        defer { receiver.stopWindow() }
        try await Task.sleep(for: .milliseconds(120))
        let path = try String(contentsOfFile: tool.path + ".path", encoding: .utf8).trimmingCharacters(in: .newlines)
        let pin = try XCTUnwrap(receiver.code)
        XCTAssertEqual(pin.count, 4)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "pin \(pin)\n")
        await receiver.stopWindow()?.value
        XCTAssertNil(receiver.code)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }

    @MainActor func testAirPlayDeclinesMissingPairingFeatures() async throws {
        let tool = try fixture("echo 'No configuration support'")
        let receiver = AirPlayReceiver()
        await receiver.startWindow(executable: tool.path)
        XCTAssertNotNil(receiver.error)
        XCTAssertNil(receiver.windowName)
    }
}
