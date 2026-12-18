import AppKit
import XCTest
@testable import MirrorCore
@testable import PhoneMirror

final class AndroidKeyboardTests: XCTestCase {
    private func action(_ code: UInt16, _ flags: NSEvent.ModifierFlags = [], _ text: String? = nil,
                        typing: Bool = true) -> AndroidKeyboard? {
        AndroidKeyboard.action(code: code, flags: flags, characters: text, typing: typing)
    }

    func testTypingRequiresOptInAndLeavesMacShortcutsAlone() {
        XCTAssertNil(action(0, [], "a", typing: false))
        XCTAssertNil(action(53, typing: false))
        XCTAssertEqual(action(53), .endTyping)
        XCTAssertEqual(action(0, .shift, "A"), .send(.character("A")))
        XCTAssertEqual(action(44, .shift, "?"), .send(.character("?")))
        XCTAssertEqual(action(0, [], "中"), .unsupported)
        XCTAssertNil(action(8, .command, "c"))
        XCTAssertNil(action(9, .option, "v"))
        XCTAssertNil(action(4, .option, "h"))
        XCTAssertNil(action(12, .command, "q"))
        XCTAssertNil(action(0, .control))
    }

    func testEditAndSystemShortcuts() {
        XCTAssertEqual(action(36), .send(.key(.enter)))
        XCTAssertEqual(action(51), .send(.key(.backspace)))
        XCTAssertEqual(action(123, [.numericPad, .shift]), .send(.key(.left, shift: true)))
        XCTAssertEqual(action(6, .command), .send(.undo))
        XCTAssertEqual(action(6, [.shift, .command]), .send(.redo))
        let shortcuts: [UInt16: AndroidKeyboard] = [40: .toggleTyping, 5: .startGame, 46: .toggleAudio, 2: .toggleDisplay,
            37: .send(.key(.power)), 32: .send(.key(.wake)), 45: .send(.notifications), 12: .send(.quickSettings),
            1: .send(.key(.overview)), 15: .send(.rotate), 123: .send(.key(.back)),
            125: .send(.key(.volumeDown)), 126: .send(.key(.volumeUp))]
        for (code, expected) in shortcuts {
            XCTAssertEqual(action(code, .option, typing: false), expected)
        }
        XCTAssertFalse(AndroidKeyboard.send(.key(.power)).canRepeat)
        XCTAssertFalse(AndroidKeyboard.toggleDisplay.canRepeat)
        XCTAssertTrue(AndroidKeyboard.send(.key(.backspace)).canRepeat)
        XCTAssertTrue(AndroidKeyboard.send(.character("a")).canRepeat)
    }

    @MainActor func testNoControlBeforeFirstFrameAndAudioVersionGate() async {
        for (version, both) in [("12.1", false), ("13", true), ("15", true)] {
            let phone = Device(platform: .android, serial: "test", name: "test", model: nil, systemVersion: version,
                               connection: .connected, hint: nil)
            let model = AndroidMirrorModel(device: phone, app: nil)
            model.setInput(true)
            XCTAssertFalse(model.perform(.toggleTyping))
            XCTAssertFalse(model.perform(.toggleDisplay))
            XCTAssertFalse(model.perform(.send(.key(.wake))))
            XCTAssertFalse(model.typing); XCTAssertFalse(model.displayOffRequested)
            XCTAssertEqual(model.canDuplicateAudio, both)
            model.stop()
        }
    }
}
