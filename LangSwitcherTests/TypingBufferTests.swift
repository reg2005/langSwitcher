import XCTest
import AppKit
@testable import LangSwitcher

final class TypingBufferTests: XCTestCase {

    private func action(_ keyCode: UInt16, _ mods: NSEvent.ModifierFlags = [], _ chars: String? = nil) -> TypingBuffer.KeyAction {
        TypingBuffer.action(keyCode: keyCode, modifiers: mods, characters: chars)
    }

    // MARK: - Key classification

    func testPlainCharactersAreInserted() {
        XCTAssertEqual(action(0x05, [], "g"), .insert("g"))
        XCTAssertEqual(action(0x05, .shift, "G"), .insert("G"))
        XCTAssertEqual(action(0x31, [], " "), .insert(" "))
        XCTAssertEqual(action(0x2B, [], ","), .insert(","))  // "б" key in the US layout
        XCTAssertEqual(action(0x05, [], "п"), .insert("п"))
    }

    func testBackspace() {
        XCTAssertEqual(action(0x33, [], "\u{7F}"), .deleteBackward)
        XCTAssertEqual(action(0x33, .shift, "\u{7F}"), .deleteBackward)
        XCTAssertEqual(action(0x33, .option, "\u{7F}"), .reset)   // delete word
        XCTAssertEqual(action(0x33, .command, "\u{7F}"), .reset)  // delete line
        XCTAssertEqual(action(0x33, .control, "\u{08}"), .reset)
    }

    func testNavigationAndSubmitKeysReset() {
        for keyCode: UInt16 in [0x24, 0x4C, 0x30, 0x35, 0x75, 0x73, 0x77, 0x74, 0x79, 0x7B, 0x7C, 0x7D, 0x7E] {
            XCTAssertEqual(action(keyCode, [], "x"), .reset, "keyCode 0x\(String(keyCode, radix: 16))")
        }
    }

    func testShortcutsReset() {
        XCTAssertEqual(action(0x09, .command, "v"), .reset)   // ⌘V paste
        XCTAssertEqual(action(0x06, .command, "z"), .reset)   // ⌘Z undo
        XCTAssertEqual(action(0x20, .control, "\u{15}"), .reset) // ⌃U kill line
        XCTAssertEqual(action(0x0B, .option, "∫"), .reset)    // ⌥B word back in a terminal
    }

    func testControlAndFunctionKeyCharactersReset() {
        XCTAssertEqual(action(0x60, [], "\u{F708}"), .reset)  // F5
        XCTAssertEqual(action(0x0E, [], "\u{1B}"), .reset)
    }

    func testDeadKeyIsIgnored() {
        XCTAssertEqual(action(0x0E, [], ""), .ignore)
        XCTAssertEqual(action(0x0E, [], nil), .ignore)
    }

    // MARK: - Buffer

    func testTypingAndBackspace() {
        var buffer = TypingBuffer()
        for c in "ghbdtm" { buffer.apply(.insert(String(c))) }
        buffer.apply(.deleteBackward)
        buffer.apply(.insert("n"))
        XCTAssertEqual(buffer.text, "ghbdtn")
    }

    func testBackspaceOnEmptyBufferStaysEmpty() {
        var buffer = TypingBuffer()
        buffer.apply(.deleteBackward)
        XCTAssertTrue(buffer.isEmpty)
    }

    func testResetClears() {
        var buffer = TypingBuffer()
        buffer.apply(.insert("abc"))
        buffer.apply(.reset)
        XCTAssertTrue(buffer.isEmpty)
        buffer.apply(.insert("d"))
        buffer.apply(.ignore)
        XCTAssertEqual(buffer.text, "d")
    }

    func testBufferKeepsOnlyTheTail() {
        var buffer = TypingBuffer(maxLength: 5)
        buffer.apply(.insert("abcdefg"))
        XCTAssertEqual(buffer.text, "cdefg")
    }

    func testApplyReplacementPlan() {
        var buffer = TypingBuffer()
        buffer.apply(.insert("Привет ghbdtn"))
        buffer.apply(ReplacementPlan(deleteCount: 6, insertText: "привет"))
        XCTAssertEqual(buffer.text, "Привет привет")
    }

    func testApplyReplacementPlanLongerThanBufferResets() {
        var buffer = TypingBuffer()
        buffer.apply(.insert("abc"))
        buffer.apply(ReplacementPlan(deleteCount: 4, insertText: "x"))
        XCTAssertTrue(buffer.isEmpty)
    }

    // MARK: - Verification against the text before the caret

    func testMatchesWhenTextEndsWithBuffer() {
        XCTAssertTrue(TypingBuffer.matches(textBeforeCaret: "Hello ghbdtn", buffer: "ghbdtn", deleteCount: 6))
        XCTAssertTrue(TypingBuffer.matches(textBeforeCaret: "ghbdtn", buffer: "ghbdtn", deleteCount: 6))
        XCTAssertTrue(TypingBuffer.matches(textBeforeCaret: "a\nghbdtn", buffer: "ghbdtn", deleteCount: 6))
    }

    func testDoesNotMatchWhenTextDiffers() {
        // Autocorrect or auto-closed brackets changed the text.
        XCTAssertFalse(TypingBuffer.matches(textBeforeCaret: "ghbdtn]", buffer: "ghbdtn", deleteCount: 6))
        XCTAssertFalse(TypingBuffer.matches(textBeforeCaret: "a — b", buffer: "a -- b", deleteCount: 1))
        XCTAssertFalse(TypingBuffer.matches(textBeforeCaret: "", buffer: "x", deleteCount: 1))
        XCTAssertFalse(TypingBuffer.matches(textBeforeCaret: "x", buffer: "", deleteCount: 0))
    }

    func testDoesNotMatchWhenWordStartedBeforeTheBuffer() {
        // Caret moved to the end of "ghbd", then "tn" typed: converting "tn" alone would be wrong.
        XCTAssertFalse(TypingBuffer.matches(textBeforeCaret: "ghbdtn", buffer: "tn", deleteCount: 2))
        // But a word fully inside the buffer is fine.
        XCTAssertTrue(TypingBuffer.matches(textBeforeCaret: "ghbd tn", buffer: " tn", deleteCount: 2))
    }

    func testNonBreakingSpaceMatchesSpace() {
        XCTAssertTrue(TypingBuffer.matches(textBeforeCaret: "a\u{00A0}ghbdtn", buffer: " ghbdtn", deleteCount: 6))
    }

    func testRequireLineStart() {
        XCTAssertTrue(TypingBuffer.matches(textBeforeCaret: "ghbdtn rfr", buffer: "ghbdtn rfr", deleteCount: 10, requireLineStart: true))
        XCTAssertTrue(TypingBuffer.matches(textBeforeCaret: "first\nghbdtn", buffer: "ghbdtn", deleteCount: 6, requireLineStart: true))
        XCTAssertFalse(TypingBuffer.matches(textBeforeCaret: "Привет ghbdtn", buffer: " ghbdtn", deleteCount: 6, requireLineStart: true))
    }

    // MARK: - Replacement plan

    func testReplacementPlanWholeWord() {
        XCTAssertEqual(ReplacementPlan.make(original: "ghbdtn", replacement: "привет"),
                       ReplacementPlan(deleteCount: 6, insertText: "привет"))
    }

    func testReplacementPlanKeepsCommonPrefix() {
        XCTAssertEqual(ReplacementPlan.make(original: "Привет ghbdtn", replacement: "Привет привет"),
                       ReplacementPlan(deleteCount: 6, insertText: "привет"))
    }

    func testReplacementPlanNothingToDo() {
        XCTAssertNil(ReplacementPlan.make(original: "abc", replacement: "abc"))
        XCTAssertNil(ReplacementPlan.make(original: "", replacement: ""))
    }

    func testReplacingSelectionAtTheEnd() {
        XCTAssertEqual(ReplacementPlan.replacing(selection: "ghbdtn", with: "привет", in: "Hi ghbdtn"),
                       ReplacementPlan(deleteCount: 6, insertText: "привет"))
    }

    func testReplacingSelectionInTheMiddleRetypesTheRest() {
        XCTAssertEqual(ReplacementPlan.replacing(selection: "ghbdtn", with: "привет", in: "ghbdtn rfr"),
                       ReplacementPlan(deleteCount: 10, insertText: "привет rfr"))
    }

    func testReplacingSelectionNotFoundOrAmbiguous() {
        XCTAssertNil(ReplacementPlan.replacing(selection: "zzz", with: "ячч", in: "ghbdtn"))
        XCTAssertNil(ReplacementPlan.replacing(selection: "rfr", with: "как", in: "rfr b rfr"))
        XCTAssertNil(ReplacementPlan.replacing(selection: "", with: "", in: "abc"))
        XCTAssertNil(ReplacementPlan.replacing(selection: "abcd", with: "фисв", in: "abc"))
    }

    func testReplacingSelectionWithNBSP() {
        XCTAssertEqual(ReplacementPlan.replacing(selection: "ghbdtn\u{00A0}rfr", with: "привет как", in: "ghbdtn rfr"),
                       ReplacementPlan(deleteCount: 10, insertText: "привет как"))
    }

    // MARK: - Selection gesture tracking

    func testDragMayLeaveSelection() {
        var t = SelectionGestureTracker()
        t.mouseDown()
        t.mouseDragged()
        t.mouseUp(clickCount: 1)
        XCTAssertTrue(t.mayHaveSelection)
    }

    func testDoubleAndTripleClickMayLeaveSelection() {
        var t = SelectionGestureTracker()
        t.mouseDown(); t.mouseUp(clickCount: 1)
        XCTAssertFalse(t.mayHaveSelection)
        t.mouseDown(); t.mouseUp(clickCount: 2)
        XCTAssertTrue(t.mayHaveSelection)
        t.mouseDown(); t.mouseUp(clickCount: 3)
        XCTAssertTrue(t.mayHaveSelection)
    }

    func testPlainClickClearsSelection() {
        var t = SelectionGestureTracker()
        t.mouseDown(); t.mouseDragged(); t.mouseUp(clickCount: 1)
        t.mouseDown(); t.mouseUp(clickCount: 1)
        XCTAssertFalse(t.mayHaveSelection)
    }

    func testTypingClearsSelection() {
        var t = SelectionGestureTracker()
        t.mouseDown(); t.mouseDragged(); t.mouseUp(clickCount: 1)
        t.keyTyped()
        XCTAssertFalse(t.mayHaveSelection)
        t.mouseDown(); t.mouseUp(clickCount: 2)
        t.reset()
        XCTAssertFalse(t.mayHaveSelection)
    }

    // MARK: - Target app

    func testTerminalsAreRecognised() {
        XCTAssertEqual(TargetApp.kind(bundleID: "com.mitchellh.ghostty"), .terminal)
        XCTAssertEqual(TargetApp.kind(bundleID: "com.apple.Terminal"), .terminal)
        XCTAssertEqual(TargetApp.kind(bundleID: "com.googlecode.iterm2"), .terminal)
    }

    func testCodeEditorsAreRecognised() {
        XCTAssertEqual(TargetApp.kind(bundleID: "com.microsoft.VSCode"), .codeEditor)
        XCTAssertEqual(TargetApp.kind(bundleID: "com.todesktop.230313mzl4w4u92"), .codeEditor)
    }

    func testOtherApps() {
        XCTAssertEqual(TargetApp.kind(bundleID: "com.apple.Notes"), .other)
        XCTAssertEqual(TargetApp.kind(bundleID: nil), .other)
    }

    // MARK: - Synthetic events

    func testSyntheticEventMarkerRoundTrip() throws {
        let source = CGEventSource(stateID: .hidSystemState)
        let cgEvent = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: 0x33, keyDown: true))
        let plain = try XCTUnwrap(NSEvent(cgEvent: cgEvent))
        XCTAssertFalse(AccessibilityService.isSynthetic(plain))

        cgEvent.setIntegerValueField(.eventSourceUserData, value: AccessibilityService.syntheticEventMarker)
        let marked = try XCTUnwrap(NSEvent(cgEvent: cgEvent))
        XCTAssertTrue(AccessibilityService.isSynthetic(marked))
    }
}
