import XCTest
@testable import MirrorCore

final class PhoneClipboardTests: XCTestCase {
    func testScrcpyGetCopyCutSelectAndSyncWithoutPaste() throws {
        XCTAssertEqual(AndroidClipboardPacket.request(.current), Data([8,0]))
        XCTAssertEqual(AndroidClipboardPacket.request(.copy), Data([8,1]))
        XCTAssertEqual(AndroidClipboardPacket.request(.cut), Data([8,2]))
        XCTAssertEqual(MirrorInput.selectAll(), Data([0,0,0,0,0,29,0,0,0,0,0,0,16,0, 0,1,0,0,0,29,0,0,0,0,0,0,16,0]))
        let sync = try XCTUnwrap(MirrorInput.paste("中\n🍎", insert: false))
        XCTAssertEqual(sync.prefix(14), Data([9,0,0,0,0,0,0,0,0,0,0,0,0,8]))
        XCTAssertEqual(sync.dropFirst(14), Data("中\n🍎".utf8))
    }

    func testScrcpyReadsExactFramesAndDrainsOversizeText() throws {
        var stream = Data([0,0,0,16,1]) + Data(repeating: 65, count: 4097)
        stream.append(Data([0,0,0,0,8]) + Data("中\n🍎".utf8))
        stream.append(Data([0,0,0,0,0, 0,0,0,0,1,255, 0,255,255,255,255]))
        func next() throws -> PhoneClipboardResult {
            try AndroidClipboardPacket.read { n in
                guard n <= stream.count else { throw MirrorError.disconnected }
                defer { stream.removeFirst(n) }
                return Data(stream.prefix(n))
            }
        }
        XCTAssertEqual(try next(), .tooLarge)
        XCTAssertEqual(try next(), .text("中\n🍎"))
        XCTAssertEqual(try next(), .empty)
        XCTAssertEqual(try next(), .unavailable)
        XCTAssertThrowsError(try next())
        XCTAssertThrowsError(try AndroidClipboardPacket.read { _ in Data([2]) })
    }

    func testIOSReplyFraming() throws {
        let pipe = Pipe()
        let frame = Data([67,80,8,0]) + Data("中\n🍎".utf8)
        try pipe.fileHandleForWriting.write(contentsOf: frame + Data([67,80,0,0, 67,80,255,255, 67,80,9,0,99]))
        try pipe.fileHandleForWriting.close()
        let file = pipe.fileHandleForReading
        XCTAssertEqual(IOSClipboardPacket.read(file), .text("中\n🍎"))
        XCTAssertEqual(IOSClipboardPacket.read(file), .empty)
        XCTAssertEqual(IOSClipboardPacket.read(file), .unavailable)
        XCTAssertEqual(IOSClipboardPacket.read(file), .unavailable)
    }
}
