import XCTest
@testable import Sukima

final class CommandIMESwitcherTests: XCTestCase {
    private let leftKey = CommandTapStateMachine.leftCommandKeyCode
    private let rightKey = CommandTapStateMachine.rightCommandKeyCode

    func testLeftCommandSingleTapSwitchesToEnglish() {
        var machine = CommandTapStateMachine(maxTapDuration: 0.6)

        let down = machine.handleFlagsChanged(
            keyCode: leftKey, leftCommandDown: true, rightCommandDown: false, hasOtherModifiers: false, timestamp: 10.0
        )
        XCTAssertNil(down)

        let up = machine.handleFlagsChanged(
            keyCode: leftKey, leftCommandDown: false, rightCommandDown: false, hasOtherModifiers: false, timestamp: 10.12
        )
        XCTAssertEqual(up, .switchToEnglish)
        XCTAssertEqual(machine.state, .idle)
    }

    func testRightCommandSingleTapSwitchesToJapanese() {
        var machine = CommandTapStateMachine(maxTapDuration: 0.6)

        let down = machine.handleFlagsChanged(
            keyCode: rightKey, leftCommandDown: false, rightCommandDown: true, hasOtherModifiers: false, timestamp: 20.0
        )
        XCTAssertNil(down)

        let up = machine.handleFlagsChanged(
            keyCode: rightKey, leftCommandDown: false, rightCommandDown: false, hasOtherModifiers: false, timestamp: 20.20
        )
        XCTAssertEqual(up, .switchToJapanese)
        XCTAssertEqual(machine.state, .idle)
    }

    func testShortcutCombinationDoesNotTrigger() {
        var machine = CommandTapStateMachine(maxTapDuration: 0.6)

        XCTAssertNil(machine.handleFlagsChanged(
            keyCode: leftKey, leftCommandDown: true, rightCommandDown: false, hasOtherModifiers: false, timestamp: 1.0
        ))
        // Simulate pressing 'C' while Command is held
        machine.handleOtherInput()

        let up = machine.handleFlagsChanged(
            keyCode: leftKey, leftCommandDown: false, rightCommandDown: false, hasOtherModifiers: false, timestamp: 1.15
        )
        XCTAssertNil(up)
        XCTAssertEqual(machine.state, .idle)
    }

    func testModifierChordDoesNotTrigger() {
        var machine = CommandTapStateMachine(maxTapDuration: 0.6)

        // Press Left Command
        XCTAssertNil(machine.handleFlagsChanged(
            keyCode: leftKey, leftCommandDown: true, rightCommandDown: false, hasOtherModifiers: false, timestamp: 1.0
        ))
        // Press Shift while Command is held
        XCTAssertNil(machine.handleFlagsChanged(
            keyCode: 56, leftCommandDown: true, rightCommandDown: false, hasOtherModifiers: true, timestamp: 1.05
        ))
        // Release Shift first
        XCTAssertNil(machine.handleFlagsChanged(
            keyCode: 56, leftCommandDown: true, rightCommandDown: false, hasOtherModifiers: false, timestamp: 1.10
        ))
        // Release Left Command
        XCTAssertNil(machine.handleFlagsChanged(
            keyCode: leftKey, leftCommandDown: false, rightCommandDown: false, hasOtherModifiers: false, timestamp: 1.15
        ))
    }

    func testModifierPressedBeforeCommandDoesNotTrigger() {
        var machine = CommandTapStateMachine(maxTapDuration: 0.6)

        // Shift already held when Left Command is pressed
        XCTAssertNil(machine.handleFlagsChanged(
            keyCode: leftKey, leftCommandDown: true, rightCommandDown: false, hasOtherModifiers: true, timestamp: 1.0
        ))
        // Shift released first
        XCTAssertNil(machine.handleFlagsChanged(
            keyCode: 56, leftCommandDown: true, rightCommandDown: false, hasOtherModifiers: false, timestamp: 1.05
        ))
        // Left Command released
        XCTAssertNil(machine.handleFlagsChanged(
            keyCode: leftKey, leftCommandDown: false, rightCommandDown: false, hasOtherModifiers: false, timestamp: 1.10
        ))
    }

    func testBothCommandsPressedDoesNotTrigger() {
        var machine = CommandTapStateMachine(maxTapDuration: 0.6)

        XCTAssertNil(machine.handleFlagsChanged(
            keyCode: leftKey, leftCommandDown: true, rightCommandDown: false, hasOtherModifiers: false, timestamp: 1.0
        ))
        XCTAssertNil(machine.handleFlagsChanged(
            keyCode: rightKey, leftCommandDown: true, rightCommandDown: true, hasOtherModifiers: false, timestamp: 1.05
        ))
        XCTAssertNil(machine.handleFlagsChanged(
            keyCode: rightKey, leftCommandDown: true, rightCommandDown: false, hasOtherModifiers: false, timestamp: 1.10
        ))
        XCTAssertNil(machine.handleFlagsChanged(
            keyCode: leftKey, leftCommandDown: false, rightCommandDown: false, hasOtherModifiers: false, timestamp: 1.15
        ))
    }

    func testLongHoldDoesNotTrigger() {
        var machine = CommandTapStateMachine(maxTapDuration: 0.6)

        XCTAssertNil(machine.handleFlagsChanged(
            keyCode: leftKey, leftCommandDown: true, rightCommandDown: false, hasOtherModifiers: false, timestamp: 1.0
        ))
        XCTAssertNil(machine.handleFlagsChanged(
            keyCode: leftKey, leftCommandDown: false, rightCommandDown: false, hasOtherModifiers: false, timestamp: 1.8
        ))
    }

    @MainActor
    func testPreferencesPersistsCommandIMEEnabled() {
        let suiteName = "CommandIMESwitcherTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs1 = SukimaPreferences(defaults: defaults)
        XCTAssertFalse(prefs1.commandIMEEnabled)

        prefs1.commandIMEEnabled = true

        let prefs2 = SukimaPreferences(defaults: defaults)
        XCTAssertTrue(prefs2.commandIMEEnabled)
    }

    func testInputSourceResolverPicksABCAndGoogleJapaneseBase() {
        let sources = [
            InputSourceDescriptor(id: "com.apple.keylayout.ABC", isASCIICapable: true, languages: ["en"]),
            InputSourceDescriptor(id: "com.google.inputmethod.Japanese.Katakana", isASCIICapable: false, languages: ["ja"]),
            InputSourceDescriptor(id: "com.google.inputmethod.Japanese.HalfWidthKana", isASCIICapable: false, languages: ["ja"]),
            InputSourceDescriptor(id: "com.google.inputmethod.Japanese.Roman", isASCIICapable: true, languages: ["en"]),
            InputSourceDescriptor(id: "com.google.inputmethod.Japanese.FullWidthRoman", isASCIICapable: false, languages: ["ja"]),
            InputSourceDescriptor(id: "com.google.inputmethod.Japanese.base", isASCIICapable: false, languages: ["ja"]),
        ]

        XCTAssertEqual(
            InputSourceResolver.preferredEnglishSourceID(from: sources, systemASCIILayoutID: "com.apple.keylayout.ABC"),
            "com.apple.keylayout.ABC"
        )
        XCTAssertEqual(
            InputSourceResolver.preferredJapaneseSourceID(from: sources),
            "com.google.inputmethod.Japanese.base"
        )
    }

    func testInputSourceResolverFallsBackToRomanWhenNoKeylayoutExists() {
        let sources = [
            InputSourceDescriptor(id: "com.google.inputmethod.Japanese.Roman", isASCIICapable: true, languages: ["en"]),
            InputSourceDescriptor(id: "com.google.inputmethod.Japanese.base", isASCIICapable: false, languages: ["ja"]),
        ]

        XCTAssertEqual(
            InputSourceResolver.preferredEnglishSourceID(from: sources, systemASCIILayoutID: nil),
            "com.google.inputmethod.Japanese.Roman"
        )
    }
}
