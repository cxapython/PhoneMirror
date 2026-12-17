import XCTest
@testable import MirrorCore

final class AndroidControlTests: XCTestCase {
    func testControlFramesAndVirtualDisplayIsolation() {
        let system: [(AndroidControl, [UInt8])] = [(.notifications, [5]), (.quickSettings, [6]),
            (.collapse, [7]), (.display(on: false), [10,0]), (.display(on: true), [10,1]), (.rotate, [11])]
        for (command, bytes) in system {
            XCTAssertTrue(command.requiresMainDisplay)
            XCTAssertEqual(MirrorInput.command(command), Data(bytes))
        }
        for key: AndroidMirrorKey in [.wake, .sleep, .power, .notifications] {
            XCTAssertTrue(AndroidControl.key(key).requiresMainDisplay)
        }
        XCTAssertFalse(AndroidControl.key(.backspace).requiresMainDisplay)
        XCTAssertFalse(AndroidControl.undo.requiresMainDisplay)
        XCTAssertFalse(AndroidControl.character("g").requiresMainDisplay)
    }

    func testDirectCharactersAreNotClipboardUpdates() {
        for n: UInt8 in 32...126 {
            let text = String(Unicode.Scalar(n))
            XCTAssertEqual(MirrorInput.command(.character(text)), Data([1,0,0,0,1,n]))
        }
        for invalid in ["", "ab", "\0", "\r", "\u{7F}", "中", "🙂"] {
            XCTAssertNil(MirrorInput.command(.character(invalid)))
        }
    }

    func testEditKeysIncludeReleaseAndModifiers() {
        let commands: [(AndroidControl, UInt8, UInt8, UInt8)] = [(.undo,54,16,0), (.redo,54,16,1),
            (.key(.left, shift: true),21,0,1), (.key(.sleep),223,0,0), (.key(.wake),224,0,0)]
        for (command, code, ctrl, shift) in commands {
            XCTAssertEqual(MirrorInput.command(command), Data([0,0,0,0,0,code,0,0,0,0,0,0,ctrl,shift,
                                                               0,1,0,0,0,code,0,0,0,0,0,0,ctrl,shift]))
        }
    }

    func testAudioDuplicationRequiresPlaybackSource() {
        XCTAssertEqual(AndroidAudioRoute.mac.options, ["audio_codec=raw", "audio_source=output"])
        XCTAssertEqual(AndroidAudioRoute.both.options, ["audio_codec=raw", "audio_source=playback", "audio_dup=true"])
    }
}
