import AppKit
import XCTest
@testable import PhoneMirror

@MainActor
final class MirrorWindowEffectsTests: XCTestCase {
    private func makeWindow() -> MirrorPlaybackWindow {
        _ = NSApplication.shared
        let window = MirrorPlaybackWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 520),
                                          styleMask: [.titled, .resizable, .closable, .miniaturizable],
                                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    private func event(_ code: UInt16, flags: NSEvent.ModifierFlags = .option, repeatKey: Bool = false) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                      timestamp: 0, windowNumber: 0, context: nil, characters: "",
                                      charactersIgnoringModifiers: "", isARepeat: repeatKey, keyCode: code))
    }

    func testGhostIsTemporaryAndIndependentOfOtherWindows() async throws {
        let a = makeWindow(), b = makeWindow()
        defer { a.close(); b.close() }
        var cancelled = 0
        a.onPassThrough = { cancelled += 1 }
        XCTAssertTrue(a.effects.handle(try event(4))) // H
        XCTAssertTrue(a.ignoresMouseEvents)
        XCTAssertFalse(a.canBecomeKey)
        XCTAssertEqual(a.level, .floating)
        XCTAssertEqual(a.alphaValue, 0.65, accuracy: 0.01)
        XCTAssertTrue(a.effects.handle(try event(4, repeatKey: true)))
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(b.alphaValue, 1)
        XCTAssertEqual(b.level, .normal)
        XCTAssertFalse(b.ignoresMouseEvents)
        a.effects.restoreInteraction()
        XCTAssertEqual(a.alphaValue, 1)
        XCTAssertFalse(a.ignoresMouseEvents)
        XCTAssertTrue(a.canBecomeKey)
        XCTAssertEqual(a.level, .normal)
        a.effects.appearance.pinned = true
        a.effects.appearance.opacity = 45
        a.effects.toggleGhost()
        XCTAssertEqual(a.alphaValue, 0.45, accuracy: 0.01)
        a.effects.toggleGhost()
        XCTAssertEqual(a.alphaValue, 0.45, accuracy: 0.01)
        XCTAssertEqual(a.level, .floating)
        XCTAssertFalse(a.ignoresMouseEvents)
    }

    func testPassThroughWithoutPinOrOpacityAndReset() async throws {
        let window = makeWindow()
        defer { window.close() }
        XCTAssertTrue(window.effects.handle(try event(35))) // P
        XCTAssertTrue(window.ignoresMouseEvents)
        XCTAssertEqual(window.alphaValue, 1)
        XCTAssertEqual(window.level, .normal)
        window.effects.restoreInteraction()
        window.effects.appearance.hiddenTitle = true
        XCTAssertEqual(window.titleVisibility, .hidden)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(window.standardWindowButton(.closeButton)?.isHidden == true)
        window.effects.appearance.opacity = 40
        window.effects.appearance.pinned = true
        XCTAssertTrue(window.effects.handle(try event(29))) // 0
        XCTAssertEqual(window.effects.appearance, MirrorAppearance())
        XCTAssertFalse(window.ignoresMouseEvents)
        XCTAssertEqual(window.alphaValue, 1)
        XCTAssertFalse(window.titlebarAppearsTransparent)
        XCTAssertFalse(window.styleMask.contains(.fullSizeContentView))
        XCTAssertTrue(window.standardWindowButton(.closeButton)?.isHidden == false)
    }

    func testOpacityLimitsAndOtherShortcuts() async throws {
        let effects = MirrorWindowEffects()
        XCTAssertFalse(effects.handle(try event(4, flags: .command)))
        XCTAssertFalse(effects.handle(try event(35, flags: [])))
        XCTAssertFalse(effects.handle(try event(9))) // clipboard shortcut
        for _ in 0..<30 { XCTAssertTrue(effects.handle(try event(27))) }
        XCTAssertEqual(effects.appearance.opacity, 20)
        XCTAssertTrue(effects.handle(try event(24, flags: [.shift, .option])))
        XCTAssertEqual(effects.appearance.opacity, 25)
        for _ in 0..<30 { XCTAssertTrue(effects.handle(try event(24))) }
        XCTAssertEqual(effects.appearance.opacity, 100)
    }

    func testFullScreenSuspendsAndRestoresWindowStyleOnly() async throws {
        let window = makeWindow()
        defer { window.close() }
        let style = MirrorAppearance(pinned: true, hiddenTitle: true, opacity: 55)
        window.effects.appearance = style
        window.effects.toggleGhost()
        window.effects.setFullScreen(true)
        XCTAssertFalse(window.ignoresMouseEvents)
        XCTAssertEqual(window.alphaValue, 1)
        XCTAssertEqual(window.level, .normal)
        XCTAssertFalse(window.effects.handle(try event(4)))
        window.effects.setFullScreen(false)
        XCTAssertEqual(window.effects.appearance, style)
        XCTAssertEqual(window.alphaValue, 0.55, accuracy: 0.01)
        XCTAssertEqual(window.level, .floating)
        XCTAssertFalse(window.ignoresMouseEvents)
        XCTAssertEqual(window.titleVisibility, .hidden)
    }
}
