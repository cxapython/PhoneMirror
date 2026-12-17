import AVFoundation
import XCTest
@testable import MirrorCore

final class AndroidMirrorAudioTests: XCTestCase {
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
