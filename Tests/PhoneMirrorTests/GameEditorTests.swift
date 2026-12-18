import AppKit
import SwiftUI
import XCTest
@testable import MirrorCore
@testable import PhoneMirror

@MainActor
final class GameEditorTests: XCTestCase {
    private final class Sink: GameTouchSink {
        var frames = [HIDGameInput.Frame]()
        func sendGameFrame(_ frame: HIDGameInput.Frame) -> Bool { frames.append(frame); return true }
        func cancelInput() {}
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func key(_ code: UInt16, down: Bool = true) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(with: down ? .keyDown : .keyUp, location: .zero, modifierFlags: [],
                                       timestamp: 0, windowNumber: 0, context: nil, characters: "",
                                       charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
    }

    func testCaptureConflictsCancelAndPlayback() throws {
        let defaults = try makeDefaults()
        let game = MirrorGameMode(defaults: defaults)
        let sink = Sink()
        game.edit(using: sink)
        let point = CGPoint(x: 0.4, y: 0.75)
        game.beginCapture(at: point)
        XCTAssertTrue(game.handle(try key(13))) // W
        XCTAssertTrue(game.message?.contains("WASD") == true)
        XCTAssertNotNil(game.capture)
        XCTAssertTrue(game.handle(try key(53)))
        XCTAssertNil(game.capture)
        XCTAssertEqual(game.mode, .editing)
        XCTAssertEqual(game.layout, game.defaultLayout)
        game.beginCapture(at: point)
        XCTAssertTrue(game.handle(try key(15))) // R
        let added = try XCTUnwrap(game.layout.markers.last)
        XCTAssertEqual(added.keys, [.r])
        XCTAssertEqual(added.point, point)
        game.beginCapture(at: point, replacing: added)
        game.bind(.leftMouse)
        XCTAssertNotNil(game.message)
        XCTAssertEqual(game.layout.markers.last, added)
        game.bind(.middleMouse)
        XCTAssertNil(game.message)
        XCTAssertEqual(MirrorGameMode(defaults: defaults).layout.markers.last?.keys, [.middleMouse])
        game.attachInput(sink, size: CGSize(width: 2000, height: 1000))
        XCTAssertTrue(game.handle(try key(15)))
        XCTAssertTrue(sink.frames.isEmpty)
        for type in [CGEventType.otherMouseDown, .otherMouseUp] {
            let event = try XCTUnwrap(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .center))
            XCTAssertTrue(game.handle(try XCTUnwrap(NSEvent(cgEvent: event))))
        }
        XCTAssertEqual(sink.frames, [[point, nil, nil, nil, nil], [nil, nil, nil, nil, nil]])
        game.exit()
    }

    func testLegacyProfileMigrationAndScriptLifecycle() throws {
        let defaults = try makeDefaults()
        let old = Data(#"{"positions":{"skill":[0.32,0.7]},"hidden":["attack"],"stickRadius":0.18,"sensitivity":1.5}"#.utf8)
        defaults.set(["旧布局": old], forKey: "mirror.hid.game.layouts.v1")
        defaults.set("旧布局", forKey: "mirror.hid.game.last")
        let game = MirrorGameMode(defaults: defaults)
        XCTAssertEqual(game.layout[.skill], CGPoint(x: 0.32, y: 0.7))
        XCTAssertFalse(game.layout.isVisible(.attack))
        XCTAssertEqual(game.layout.stickRadius, 0.18)
        XCTAssertEqual(game.layout.sensitivity, 1.5)
        let legacy = game.layout
        game.newBlank(as: "  赛车  ")
        XCTAssertEqual(game.profile, "赛车")
        XCTAssertEqual(game.layout, HIDGameLayout(blank: true))
        try game.layout.bind(.r, at: .zero)
        game.duplicate(as: "副本")
        game.remove(try XCTUnwrap(game.layout.markers.last?.id))
        game.rename(to: "赛车")
        XCTAssertEqual(game.profile, "副本")
        game.rename(to: "竞速")
        XCTAssertFalse(game.names.contains("副本"))
        let restored = MirrorGameMode(defaults: defaults)
        XCTAssertEqual(restored.profile, "竞速")
        XCTAssertEqual(restored.layout, HIDGameLayout(blank: true))
        restored.select("赛车")
        XCTAssertEqual(restored.layout.markers.last?.keys, [.r])
        restored.select("旧布局")
        XCTAssertEqual(restored.layout, legacy)
        restored.deleteProfile()
        XCTAssertFalse(restored.names.contains("旧布局"))
        XCTAssertEqual(restored.profile, "原神")
        restored.rename(to: "改名")
        restored.deleteProfile()
        XCTAssertEqual(restored.profile, "原神")
        restored.remove("attack")
        XCTAssertNotEqual(restored.layout, restored.defaultLayout)
        restored.restorePreset()
        XCTAssertEqual(MirrorGameMode(defaults: defaults).layout, restored.defaultLayout)
        restored.useScope("android.device.package")
        XCTAssertEqual(restored.names, ["原神"])
        restored.remove("attack")
        restored.restorePreset()
        XCTAssertEqual(restored.layout, HIDGameLayout())
    }

    func testExportImportBetweenScopesAndRejectBrokenFilesAtomically() throws {
        let defaults = try makeDefaults()
        let game = MirrorGameMode(defaults: defaults)
        try game.layout.bind(.left, at: CGPoint(x: 0.52, y: 0.67))
        game.layout.sensitivity = 2.4
        let exported = try game.exportScript()
        let other = MirrorGameMode(scope: "android.device.example", defaults: defaults)
        try other.importScript(exported)
        XCTAssertEqual(other.profile, "原神 (2)")
        XCTAssertEqual(other.layout, game.layout)
        try other.importScript(exported)
        XCTAssertEqual(other.profile, "原神 (3)")
        let stored = defaults.dictionaryRepresentation() as NSDictionary
        for data in [Data(), Data("{}".utf8), Data(#"{"command":"test"}"#.utf8), Data(repeating: 0, count: 300000)] {
            XCTAssertThrowsError(try other.importScript(data))
            XCTAssertEqual(other.layout, game.layout)
            XCTAssertEqual(other.profile, "原神 (3)")
            XCTAssertEqual(stored, defaults.dictionaryRepresentation() as NSDictionary)
        }
        other.select("原神")
        XCTAssertEqual(other.layout, HIDGameLayout())
    }

    func testImportLegacyFileAndExportCurrentScriptToDisk() throws {
        let game = MirrorGameMode(defaults: try makeDefaults())
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("备份.json")
        let legacy = Data(#"{"positions":{"jump":[0.5,0.6]},"sensitivity":2,"stickRadius":0.12}"#.utf8)
        try legacy.write(to: url)
        try game.importFile(at: url)
        XCTAssertEqual(game.profile, "备份")
        XCTAssertEqual(game.layout[.jump], CGPoint(x: 0.5, y: 0.6))
        let imported = game.layout
        try game.exportScript().write(to: url, options: .atomic)
        try game.importFile(at: url)
        XCTAssertEqual(game.profile, "备份 (2)")
        XCTAssertEqual(game.layout, imported)
    }

    func testEditorBarFitsSmallestMirrorWindow() throws {
        _ = NSApplication.shared
        let game = MirrorGameMode(defaults: try makeDefaults())
        game.edit(using: Sink())
        game.duplicate(as: String(repeating: "横屏", count: 16))
        func checkBar() {
            let bar = NSHostingController(rootView: GameEditorBar(game: game, start: {}))
            let size = bar.sizeThatFits(in: CGSize(width: 560, height: 320))
            XCTAssertLessThanOrEqual(size.width, 560)
            XCTAssertGreaterThan(size.height, 0)
            XCTAssertLessThanOrEqual(size.height, 100)
        }
        checkBar()
        game.beginCapture(at: .zero)
        game.bind(.w) // Show a conflict without moving the game out of the window.
        checkBar()
    }

    func testEditorPictureClickAndCapture() throws {
        _ = NSApplication.shared
        let game = MirrorGameMode(defaults: try makeDefaults())
        game.edit(using: Sink())
        game.newBlank(as: "测试")
        let rect = NSRect(x: 0, y: 0, width: 600, height: 500)
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = NSHostingView(rootView: GameLayoutOverlay(game: game, picture: CGSize(width: 1200, height: 600)))
        view.frame = rect
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws {
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 1, pressure: 1))
            // Exercise the hosted AppKit responder directly without making a test window key.
            let hit = try XCTUnwrap(view.hitTest(event.locationInWindow))
            switch type {
            case .leftMouseDown: hit.mouseDown(with: event)
            case .leftMouseDragged: hit.mouseDragged(with: event)
            case .leftMouseUp: hit.mouseUp(with: event)
            case .rightMouseDown: hit.rightMouseDown(with: event)
            default: XCTFail("Unexpected mouse event")
            }
            view.layoutSubtreeIfNeeded()
        }
        let surface = try XCTUnwrap(view.hitTest(NSPoint(x: 150, y: 325)))
        XCTAssertFalse(view.hitTest(NSPoint(x: 150, y: 450)) === surface)
        try mouse(.leftMouseDown, 150, 325)
        try mouse(.leftMouseUp, 150, 325)
        let point = CGPoint(x: 0.25, y: 0.25)
        let capture = try XCTUnwrap(game.capture)
        XCTAssertEqual(capture.point, point)
        try mouse(.rightMouseDown, 200, 250)
        XCTAssertNil(game.capture)
        XCTAssertEqual(game.layout.markers.last?.keys, [.rightMouse])
        XCTAssertEqual(game.layout.markers.last?.point, point)
        try mouse(.leftMouseDown, 150, 325)
        try mouse(.leftMouseDragged, 300, 250)
        try mouse(.leftMouseUp, 300, 250)
        XCTAssertNil(game.capture)
        XCTAssertEqual(game.layout.markers.last?.point, CGPoint(x: 0.5, y: 0.5))
        try mouse(.leftMouseDown, 300, 250)
        try mouse(.leftMouseUp, 300, 250)
        XCTAssertEqual(game.capture?.marker?.keys, [.rightMouse])
        XCTAssertTrue(game.handle(try key(15)))
        XCTAssertEqual(game.layout.markers.last?.keys, [.r])
    }
}
