import Foundation
import CoreMedia
import XCTest
@testable import MirrorCore

final class AndroidMirrorTests: XCTestCase {
    func testReadsSessionAndFramesFromV5Headers() throws {
        let portrait = try XCTUnwrap(AndroidMirrorSize(width: 576, height: 1280))
        let landscape = try XCTUnwrap(AndroidMirrorSize(width: 1280, height: 576))
        XCTAssertEqual(try MirrorPacket.parse(Data([0x80,0,0,0, 0,0,2,64, 0,0,5,0])), .session(portrait))
        XCTAssertEqual(try MirrorPacket.parse(Data([0x80,0,0,1, 0,0,5,0, 0,0,2,64])), .session(landscape))
        XCTAssertEqual(try MirrorPacket.parse(Data([0x40,0,0,0,0,0,0,0, 0,0,0,34])),
                       .frame(length: 34, presentationTime: 0, config: true, key: false))
        XCTAssertEqual(try MirrorPacket.parse(Data([0x20,0,0,0,0,0,0x15,0x88, 0,0,0,100])),
                       .frame(length: 100, presentationTime: 5512, config: false, key: true))
    }

    func testRejectsInvalidSessionsAndFrameLengths() {
        for data in [Data(), Data([0x80,0,0,0, 0,0,0,0, 0,0,5,0]),
                     Data([0x80,0,0,0, 0,0,0x10,0, 0,0,0x10,0]), Data(repeating: 0, count: 12),
                     Data([0,0,0,0,0,0,0,0, 0,0x40,0,1])] {
            XCTAssertThrowsError(try MirrorPacket.parse(data))
        }
    }

    func testEncodesTouchBoundariesAndKeyPairs() throws {
        let size = try XCTUnwrap(AndroidMirrorSize(width: 576, height: 1280))
        let end = try XCTUnwrap(MirrorInput.touch(1, at: CGPoint(x: 1, y: 1), size: size))
        XCTAssertEqual(Array(end), [2,1, 255,255,255,255,255,255,255,254, 0,0,2,63, 0,0,4,255,
                                   2,64, 5,0, 0,0, 0,0,0,0, 0,0,0,0])
        let start = try XCTUnwrap(MirrorInput.touch(0, at: .zero, size: size))
        XCTAssertEqual(Array(start[22..<24]), [255,255])
        XCTAssertNil(MirrorInput.touch(2, at: CGPoint(x: -0.1, y: 0), size: size))
        XCTAssertNil(MirrorInput.touch(0, at: CGPoint(x: CGFloat.nan, y: 0), size: size))
        XCTAssertNil(MirrorInput.touch(7, at: .zero, size: size))
        XCTAssertEqual(Array(MirrorInput.key(.back)), [0,0,0,0,0,4,0,0,0,0,0,0,0,0,
                                                       0,1,0,0,0,4,0,0,0,0,0,0,0,0])
    }

    func testLocalPaste() throws {
        let paste = try XCTUnwrap(MirrorInput.paste("中文"))
        XCTAssertEqual(paste.prefix(14), Data([9,0,0,0,0,0,0,0,0,1,0,0,0,6]))
        XCTAssertEqual(paste.dropFirst(14), Data("中文".utf8))
        XCTAssertNil(MirrorInput.paste(""))
        XCTAssertNil(MirrorInput.paste("a\0"))
        XCTAssertNil(MirrorInput.paste("\u{7f}"))
        XCTAssertNotNil(MirrorInput.paste("a\t\r\n"))
        XCTAssertNotNil(MirrorInput.paste(String(repeating: "x", count: 4096)))
        XCTAssertNil(MirrorInput.paste(String(repeating: "字", count: 1366)))
    }

    func testHEVCParameterSetsAndKeyframe() throws {
        // One 96×96 red frame encoded with libx265, no metadata.
        let data = try XCTUnwrap(Data(base64Encoded: "AAAAAUABDAH//wFgAAADAJAAAAMAAAMAHpWYCQAAAAFCAQEBYAAAAwCQAAADAAADAB6gMIGFllZpJMrwFoCAAAADAIAAAAMAhAAAAAFEAcFytCJAAAABKAGvE4DlMlH/8kqP/sLzw9dw9ACCMdAnJGI="))
        var parser = MirrorAnnexB(codec: .h265)
        let sample = try XCTUnwrap(parser.sample(data, presentationTime: 0, config: false, key: false))
        let format = try XCTUnwrap(sample.formatDescription)
        XCTAssertEqual(format.mediaSubType, .hevc)
        XCTAssertEqual(CMVideoFormatDescriptionGetDimensions(format).width, 96)
        let frame = try MirrorPixelDecoder().displayFrame(sample, keyFrame: true)
        XCTAssertNotNil(frame?.imageBuffer)
        XCTAssertTrue(MirrorQuality.ultra.options(codec: .h265).contains("video_codec=h265"))
        XCTAssertTrue(MirrorQuality.ultra.options.contains("max_fps=120"))
    }

    func testSplitsAnnexBAccessUnitsAndWaitsForParameters() throws {
        XCTAssertEqual(MirrorAnnexB.units(Data([0,0,0,1,0x67,0xA1, 0,0,1,0x68,0xB2, 0,0,1,0x65,0xC3])),
                       [Data([0x67,0xA1]), Data([0x68,0xB2]), Data([0x65,0xC3])])
        var decoder = MirrorAnnexB()
        XCTAssertNil(try decoder.sample(Data([0,0,1,0x65,0xC3]), presentationTime: 0, config: false, key: true))
        XCTAssertThrowsError(try decoder.sample(Data([1,2,3]), presentationTime: 0, config: false, key: false))
    }
}
