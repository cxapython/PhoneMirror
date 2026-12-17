import AVFoundation
import XCTest
@testable import MirrorCore

final class AndroidMirrorAudioTests: XCTestCase {
    func testMuteWaitsForSpeakerAndVerifiesOnlyMediaVolume() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = dir.appendingPathComponent("adb")
        try """
        #!/bin/sh
        [ "$1 $2 $3" = "-s target shell" ] || exit 1
        shift 3
        case "$*" in
          dumpsys*STREAM_MUSIC*)
            if [ ! -e "$0.ready" ]; then
              touch "$0.ready"; echo 'Devices: remote_submix'
            else
              touch "$0.speaker"; echo 'Devices: speaker(2)'
            fi ;;
          'cmd media_session volume --stream 3 --set 0 --get')
            [ -e "$0.speaker" ] || exit 1
            if [ -e "$0.set" ]; then echo 'volume is 4 in range'; else echo 'volume is 0 in range'; fi
            touch "$0.set" ;;
          *) exit 1 ;;
        esac
        """.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        XCTAssertTrue(AndroidMirrorSession.muteMedia(adb: tool.path, serial: "target"))
        XCTAssertFalse(AndroidMirrorSession.muteMedia(adb: tool.path, serial: "target"))
    }

    func testRecognizesRawAudioAndDisabledStreams() throws {
        try MirrorAudioPCM.validateCodec(Data([0, 0x72, 0x61, 0x77]))
        XCTAssertThrowsError(try MirrorAudioPCM.validateCodec(Data(repeating: 0, count: 4))) {
            guard case MirrorAudioError.unavailable = $0 else { return XCTFail("Expected unavailable: \($0)") }
        }
        for header in [Data([0, 0, 0, 1]), Data("opus".utf8), Data()] {
            XCTAssertThrowsError(try MirrorAudioPCM.validateCodec(header)) {
                guard case MirrorAudioError.invalidStream = $0 else { return XCTFail("Expected invalid codec: \($0)") }
            }
        }
    }

    func testBoundsAndAlignsRawPacketsBeforeReadingThem() throws {
        func header(length: Int, flags: UInt8 = 0) -> Data {
            Data([flags, 0, 0, 0, 0, 0, 0x42, 0x13, 0, 0, UInt8(length >> 8), UInt8(length & 255)])
        }
        XCTAssertEqual(try MirrorAudioPCM.packetLength(header(length: 4096)), 4096)
        XCTAssertEqual(try MirrorAudioPCM.packetLength(header(length: 4)), 4)
        for bad in [header(length: 0), header(length: 7), header(length: 4100), header(length: 4096, flags: 0x40), Data()] {
            XCTAssertThrowsError(try MirrorAudioPCM.packetLength(bad))
        }
    }

    func testConvertsLittleEndianSignedStereoInOrder() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: MirrorAudioPCM.sampleRate, channels: 2))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2))
        MirrorAudioPCM.fill(pcm, with: Data([0, 0x80, 0xff, 0x7f, 0, 0, 0, 0x40]))
        let channels = try XCTUnwrap(pcm.floatChannelData)
        XCTAssertEqual(pcm.frameLength, 2)
        XCTAssertEqual(channels[0][0], -1)
        XCTAssertEqual(channels[1][0], Float(Int16.max) / 32768)
        XCTAssertEqual(channels[0][1], 0)
        XCTAssertEqual(channels[1][1], 0.5)
    }
}
