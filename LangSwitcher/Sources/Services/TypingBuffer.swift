import Foundation
import AppKit

// MARK: - Typing Buffer
// Remembers what the user has just typed in the focused field, so the last word can be
// fixed by "Backspace × N + insert" instead of selecting text with ⌘⇧← and copying it.
// That is the only way that works in terminals (Ghostty, Terminal, iTerm2, the VS Code
// integrated terminal …), where keyboard selection does not exist.
//
// The buffer is a *known suffix* of the text before the caret: whatever was there before
// the last reset is unknown. Any key or event that may have moved the caret or changed
// the text in a way we cannot follow resets it.

struct TypingBuffer {

    /// What a single keyDown means for the buffer.
    enum KeyAction: Equatable {
        case insert(String)
        case deleteBackward
        case reset
        case ignore
    }

    static let defaultMaxLength = 300

    private(set) var text = ""
    let maxLength: Int

    init(maxLength: Int = TypingBuffer.defaultMaxLength) {
        self.maxLength = maxLength
    }

    var isEmpty: Bool { text.isEmpty }

    mutating func reset() {
        text = ""
    }

    mutating func apply(_ action: KeyAction) {
        switch action {
        case .insert(let chars):
            text += chars
            // Only the tail matters: keep the buffer a bounded suffix of the line.
            if text.count > maxLength {
                text = String(text.suffix(maxLength))
            }
        case .deleteBackward:
            if !text.isEmpty { text.removeLast() }
        case .reset:
            text = ""
        case .ignore:
            break
        }
    }

    /// Mirror a replacement LangSwitcher has just made before the caret.
    mutating func apply(_ plan: ReplacementPlan) {
        guard plan.deleteCount <= text.count else {
            text = ""
            return
        }
        text = String(text.dropLast(plan.deleteCount)) + plan.insertText
        if text.count > maxLength {
            text = String(text.suffix(maxLength))
        }
    }

    // MARK: Key classification

    /// Keys that move the caret, submit, or otherwise change the line in ways we cannot follow.
    static let resetKeyCodes: Set<UInt16> = [
        0x24, // Return
        0x4C, // keypad Enter
        0x30, // Tab (completion, focus change)
        0x35, // Escape
        0x75, // Forward Delete
        0x73, // Home
        0x77, // End
        0x74, // Page Up
        0x79, // Page Down
        0x72, // Help / Insert
        0x7B, 0x7C, 0x7D, 0x7E, // arrows
    ]

    static let backspaceKeyCode: UInt16 = 0x33

    /// Decide what a keyDown does to the buffer.
    /// - Parameters:
    ///   - characters: `NSEvent.characters` (layout and Shift already applied).
    static func action(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, characters: String?) -> KeyAction {
        let mods = modifiers.intersection([.command, .control, .option, .shift])

        if keyCode == backspaceKeyCode {
            // Plain Backspace deletes one character; ⌥⌫ / ⌘⌫ / ⌃⌫ delete a word or a line.
            return mods.subtracting(.shift).isEmpty ? .deleteBackward : .reset
        }
        if resetKeyCodes.contains(keyCode) {
            return .reset
        }
        // Shortcuts (⌘V, ⌘Z, ⌃U, ⌃W, ⌥B in a terminal …) can change or move anything.
        if mods.contains(.command) || mods.contains(.control) || mods.contains(.option) {
            return .reset
        }
        guard let chars = characters, !chars.isEmpty else {
            // Dead key (´ ¨ ˆ …): the composed character arrives with the next key.
            return .ignore
        }
        for scalar in chars.unicodeScalars {
            // Control characters and the private-use range AppKit uses for function keys.
            if scalar.properties.generalCategory == .control || (0xF700...0xF8FF).contains(scalar.value) {
                return .reset
            }
        }
        return .insert(chars)
    }

    // MARK: Verification against the real text

    /// Does the text the app reports before the caret agree with the buffer, so that deleting
    /// `deleteCount` characters removes exactly what we think it does?
    ///
    /// When the replaced part reaches the start of the buffer, the character just before it must
    /// be whitespace or a line start: otherwise the word began before the buffer did (the user
    /// moved the caret into the middle of a word and went on typing) and we would convert half of it.
    /// With `requireLineStart` (greedy line mode) the buffer must cover the whole line, because the
    /// line mode decides what to convert by looking at all of it.
    static func matches(textBeforeCaret: String, buffer: String, deleteCount: Int,
                        requireLineStart: Bool = false) -> Bool {
        guard !buffer.isEmpty, deleteCount <= buffer.count else { return false }
        let before = AccessibilityService.normalizedForComparison(textBeforeCaret)
        let typed = AccessibilityService.normalizedForComparison(buffer)
        guard before.hasSuffix(typed) else { return false }
        // Take it from the raw text: normalization turns line breaks into spaces
        // (it maps character for character, so the counts agree).
        let preceding = textBeforeCaret.dropLast(typed.count).last
        let atLineStart = preceding == nil || preceding?.isNewline == true
        if requireLineStart && !atLineStart {
            return false
        }
        if deleteCount == buffer.count, let preceding = preceding, !preceding.isWhitespace {
            return false
        }
        return true
    }
}

// MARK: - Replacement Plan

/// "Press Backspace `deleteCount` times, then insert `insertText`."
struct ReplacementPlan: Equatable {
    let deleteCount: Int
    let insertText: String

    /// The smallest edit at the end of `original` that turns it into `replacement`
    /// (the common prefix is left alone). Nil if there is nothing to change.
    static func make(original: String, replacement: String) -> ReplacementPlan? {
        let o = Array(original)
        let r = Array(replacement)
        var common = 0
        while common < o.count, common < r.count, o[common] == r[common] {
            common += 1
        }
        if common == o.count && common == r.count { return nil }
        return ReplacementPlan(deleteCount: o.count - common, insertText: String(r[common...]))
    }

    /// Replace a mouse-selected piece of the typed text when the caret is at the end of `typed`
    /// (a terminal, where only Backspace + insert is possible): delete from the start of the
    /// selection to the caret and type the rest again. The selection must occur in `typed`
    /// exactly once, otherwise we cannot tell which occurrence was meant.
    static func replacing(selection: String, with converted: String, in typed: String) -> ReplacementPlan? {
        // Normalization maps character for character, so indices agree with `typed`.
        let sel = Array(AccessibilityService.normalizedForComparison(selection))
        let text = Array(AccessibilityService.normalizedForComparison(typed))
        guard !sel.isEmpty, sel.count <= text.count else { return nil }
        var hits: [Int] = []
        for start in 0...(text.count - sel.count) where Array(text[start..<(start + sel.count)]) == sel {
            hits.append(start)
            if hits.count > 1 { return nil }
        }
        guard let start = hits.first else { return nil }
        let original = Array(typed)
        let replaced = String(original[..<start]) + converted + String(original[(start + sel.count)...])
        return make(original: typed, replacement: replaced)
    }
}

// MARK: - Mouse Selection Tracking

/// Tells whether the terminal may currently have a mouse selection worth reading with ⌘C, so that
/// the clipboard round-trip (and its wait when nothing is selected) is skipped otherwise.
///
/// A drag or a double/triple click selects text; a plain single click clears the selection;
/// so does typing (Ghostty's `selection-clear-on-typing`, on by default).
struct SelectionGestureTracker {
    private(set) var mayHaveSelection = false
    private var dragged = false

    mutating func mouseDown() {
        dragged = false
    }

    mutating func mouseDragged() {
        dragged = true
    }

    mutating func mouseUp(clickCount: Int) {
        mayHaveSelection = dragged || clickCount >= 2
    }

    mutating func keyTyped() {
        mayHaveSelection = false
    }

    mutating func reset() {
        mayHaveSelection = false
        dragged = false
    }
}

// MARK: - Target App

/// What kind of app has keyboard focus, as far as text replacement is concerned.
enum TargetAppKind: Equatable {
    /// Terminal emulator: no keyboard selection, the only way is Backspace + insert.
    case terminal
    /// VS Code family: the editor supports selection, the integrated terminal does not,
    /// and they share one bundle ID.
    case codeEditor
    /// Everything else: normal text fields.
    case other
}

enum TargetApp {
    static let terminalBundleIDs: Set<String> = [
        "com.mitchellh.ghostty",
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "dev.warp.Warp-Stable",
        "dev.warp.Warp",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "io.alacritty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "org.tabby",
    ]

    static let codeEditorBundleIDs: Set<String> = [
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.vscodium",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.exafunction.windsurf",
    ]

    static func kind(bundleID: String?) -> TargetAppKind {
        guard let id = bundleID else { return .other }
        if terminalBundleIDs.contains(id) { return .terminal }
        if codeEditorBundleIDs.contains(id) { return .codeEditor }
        return .other
    }
}
