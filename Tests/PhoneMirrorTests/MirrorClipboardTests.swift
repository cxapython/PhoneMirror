import AppKit
import XCTest
@testable import MirrorCore
@testable import PhoneMirror

@MainActor
final class MirrorClipboardTests: XCTestCase {
    private final class Phone {
        var result = PhoneClipboardResult.text("old phone")
        var reads: [PhoneClipboardRead] = []
        var uploads: [String] = []
        var inserts: [Bool] = []
        var selects = 0
        var delayed = false
        var pending: PhoneClipboardReply?
        @MainActor func connect(_ bridge: MirrorClipboard) {
            bridge.connect(read: { [self] action, reply in
                reads.append(action)
                if delayed { pending = reply } else { reply(result) }
                return true
            }, write: { [self] text, paste in
                uploads.append(text)
                inserts.append(paste)
                result = .text(text)
                return true
            }, select: { [self] in selects += 1; return true })
        }
    }

    private func put(_ text: String, _ board: NSPasteboard) {
        board.clearContents()
        XCTAssertTrue(board.setString(text, forType: .string))
    }

    func testBothDirectionsOnlySyncNewTextAndNeverPasteOrEcho() async {
        let board = NSPasteboard.withUniqueName()
        let bridge = MirrorClipboard(limit: 4096, board: board), phone = Phone()
        defer { bridge.disconnect(); board.releaseGlobally() }
        phone.connect(bridge)
        put("old Mac", board)
        bridge.tick()
        XCTAssertTrue(phone.reads.isEmpty)
        bridge.setMode(.both)
        XCTAssertTrue(phone.uploads.isEmpty)
        XCTAssertEqual(board.string(forType: .string), "old Mac")
        phone.result = .text("手机\n👋")
        bridge.tick()
        let received = board.changeCount
        XCTAssertEqual(board.string(forType: .string), "手机\n👋")
        bridge.tick()
        XCTAssertEqual(received, board.changeCount)
        XCTAssertTrue(phone.uploads.isEmpty)
        put("电脑发来\n🍏", board)
        let sent = board.changeCount
        bridge.tick()
        bridge.tick()
        XCTAssertEqual(phone.uploads, ["电脑发来\n🍏"])
        XCTAssertEqual(phone.inserts, [false])
        XCTAssertEqual(board.changeCount, sent)
        bridge.setMode(.off)
        put("not shared", board)
        bridge.tick()
        XCTAssertEqual(phone.uploads.count, 1)
    }

    func testExclusiveDeviceAndSkipPrivateOrOversizeText() async {
        let board = NSPasteboard.withUniqueName()
        let a = MirrorClipboard(limit: 4096, board: board), b = MirrorClipboard(limit: 8192, board: board)
        defer { a.disconnect(); b.disconnect(); board.releaseGlobally() }
        let first = Phone(), second = Phone()
        first.connect(a); second.connect(b)
        a.setMode(.toMac)
        put("only local", board)
        a.tick()
        XCTAssertTrue(first.uploads.isEmpty)
        b.setMode(.toPhone)
        XCTAssertEqual(a.mode, .off)
        put("private", board)
        board.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        b.tick()
        put(String(repeating: "字", count: 3000), board)
        b.tick()
        a.request(.current)
        b.tick()
        XCTAssertTrue(second.uploads.isEmpty)
        put("send", board)
        b.tick()
        XCTAssertEqual(second.uploads, ["send"])
        XCTAssertTrue(second.reads.isEmpty)
    }

    func testIgnoredResponsesAfterNewMacCopyAndDisconnect() async {
        let board = NSPasteboard.withUniqueName()
        let bridge = MirrorClipboard(limit: 8192, board: board), phone = Phone()
        defer { bridge.disconnect(); board.releaseGlobally() }
        phone.connect(bridge)
        phone.delayed = true
        bridge.request(.copy)
        put("new", board)
        phone.pending?(.text("stale"))
        XCTAssertEqual(board.string(forType: .string), "new")
        bridge.request(.current)
        bridge.disconnect()
        phone.pending?(.text("old session"))
        XCTAssertEqual(board.string(forType: .string), "new")
    }

    func testLatePollDoesNotOverwritePasteOrFollowAnotherDevice() async {
        let board = NSPasteboard.withUniqueName()
        let a = MirrorClipboard(limit: 4096, board: board), b = MirrorClipboard(limit: 8192, board: board)
        let first = Phone(), second = Phone()
        defer { a.disconnect(); b.disconnect(); board.releaseGlobally() }
        first.connect(a); second.connect(b)
        put("Mac", board)
        a.setMode(.both)
        first.delayed = true
        a.tick()
        a.paste()
        first.pending?(.text("stale"))
        XCTAssertEqual(board.string(forType: .string), "Mac")
        a.tick()
        b.setMode(.both)
        first.pending?(.text("another device"))
        XCTAssertEqual(board.string(forType: .string), "Mac")
        b.tick()
        XCTAssertTrue(second.uploads.isEmpty)
    }

    func testQueuedCutCancelledWhenFocusIsLost() async {
        let board = NSPasteboard.withUniqueName()
        let bridge = MirrorClipboard(limit: 4096, board: board), phone = Phone()
        defer { bridge.disconnect(); board.releaseGlobally() }
        phone.connect(bridge)
        phone.delayed = true
        bridge.setMode(.both)
        bridge.request(.cut)
        bridge.cancelQueuedAction()
        phone.pending?(.empty)
        XCTAssertEqual(phone.reads, [.current])
    }

    func testDirectKeyboardShortcutsWithAutomaticSyncOff() async throws {
        let board = NSPasteboard.withUniqueName()
        let bridge = MirrorClipboard(limit: 8192, board: board), phone = Phone()
        defer { bridge.disconnect(); board.releaseGlobally() }
        phone.connect(bridge)
        func key(_ code: UInt16, _ modifiers: NSEvent.ModifierFlags = .command) throws -> Bool {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code))
            return bridge.handle(event)
        }
        XCTAssertFalse(try key(8, .option)) // OCR stays independent
        XCTAssertFalse(try key(7, [.command, .shift]))
        XCTAssertTrue(try key(0))
        XCTAssertTrue(try key(8))
        phone.result = .text("剪切")
        XCTAssertTrue(try key(7))
        XCTAssertEqual(board.string(forType: .string), "剪切")
        put("paste", board)
        XCTAssertTrue(try key(9))
        XCTAssertTrue(try key(9, .option))
        XCTAssertEqual(phone.selects, 1)
        XCTAssertEqual(phone.reads, [.copy, .cut])
        XCTAssertEqual(phone.uploads, ["paste", "paste"])
        XCTAssertEqual(phone.inserts, [true, true])
        bridge.disconnect()
        XCTAssertFalse(try key(8))
    }
}
