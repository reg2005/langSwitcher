import Foundation
import AppKit
import ApplicationServices

// MARK: - Accessibility Service
// Handles getting and replacing selected text via macOS Accessibility API & pasteboard

final class AccessibilityService {
    
    /// Pending clipboard restore from the previous conversion (if any).
    private var pendingRestore: DispatchWorkItem?
    /// Clipboard snapshot that the pending restore is going to put back.
    private var pendingSnapshot: [NSPasteboardItem]?
    /// How long to wait after ⌘V before restoring the user's clipboard.
    /// Electron/browsers/remote desktops may read the pasteboard 300ms+ later.
    private let restoreDelay: TimeInterval = 1.0
    
    /// Check if the app has accessibility permissions
    static var hasAccessibilityPermission: Bool {
        let trusted = AXIsProcessTrusted()
        NSLog("[LangSwitcher] AXIsProcessTrusted() = \(trusted), bundle = \(Bundle.main.bundlePath)")
        return trusted
    }
    
    /// Request accessibility permissions (opens System Preferences)
    static func requestAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let result = AXIsProcessTrustedWithOptions(options)
        NSLog("[LangSwitcher] AXIsProcessTrustedWithOptions(prompt=true) = \(result)")
    }
    
    // MARK: - Selected Text Conversion
    
    /// Get selected text and replace it using clipboard-based approach.
    /// Returns false if no text was selected/copied.
    func getAndReplaceSelectedText(with converter: (String) -> String?) -> Bool {
        let savedContents = savePasteboard()
        
        // Copy selected text (⌘C)
        guard let selectedText = copySelectionText() else {
            NSLog("[LangSwitcher] getAndReplaceSelectedText: no text on clipboard after ⌘C")
            restorePasteboard(savedContents)
            return false
        }
        
        NSLog("[LangSwitcher] getAndReplaceSelectedText: copied text = '\(selectedText)'")
        
        guard let convertedText = converter(selectedText) else {
            NSLog("[LangSwitcher] getAndReplaceSelectedText: converter returned nil")
            restorePasteboard(savedContents)
            return false
        }
        
        NSLog("[LangSwitcher] getAndReplaceSelectedText: pasting converted text = '\(convertedText)'")
        
        // Paste converted text
        pasteAndScheduleRestore(convertedText, saved: savedContents)
        
        return true
    }
    
    /// Outcome of a smart (no selection) conversion that selects text with the keyboard.
    enum SmartSelectionResult: Equatable {
        /// Text was replaced.
        case converted
        /// Text before the caret was read, but there was nothing to convert.
        case notConverted
        /// Nothing could be read before the caret: empty line, or an app where keyboard
        /// selection does not work (the VS Code integrated terminal).
        case nothingCopied
    }
    
    // MARK: - Smart Selection (Greedy Line)
    
    /// Select from cursor to start of line (⌘⇧←), copy, pass to converter,
    /// paste the result back. The converter is responsible for determining
    /// which portion to convert and returning the full replacement text.
    func selectLineAndReplace(with converter: (String) -> String?) -> SmartSelectionResult {
        let savedContents = savePasteboard()
        
        NSLog("[LangSwitcher] selectLineAndReplace: selecting to line start (⌘⇧←)...")
        
        // Select from cursor to beginning of line: Cmd+Shift+Left
        simulateSelectToLineStart()
        usleep(150_000) // 150ms
        
        // Copy the selection
        guard let selectedText = copySelectionText() else {
            NSLog("[LangSwitcher] selectLineAndReplace: no text copied, deselecting")
            simulateRightArrow()
            restorePasteboard(savedContents)
            return .nothingCopied
        }
        
        NSLog("[LangSwitcher] selectLineAndReplace: copied line = '\(selectedText)' (len=\(selectedText.count))")
        
        guard let convertedText = converter(selectedText) else {
            NSLog("[LangSwitcher] selectLineAndReplace: converter returned nil, deselecting")
            simulateRightArrow()
            restorePasteboard(savedContents)
            return .notConverted
        }
        
        NSLog("[LangSwitcher] selectLineAndReplace: pasting = '\(convertedText)'")
        
        // Paste (replaces the entire selection from cursor to line start)
        pasteAndScheduleRestore(convertedText, saved: savedContents)
        
        return .converted
    }
    
    // MARK: - Smart Selection (Last Word)
    
    /// Longest word (in characters) we are willing to re-select with ⇧←.
    private let maxLastWordLength = 200
    
    /// When no text is selected, convert the last typed word.
    ///
    /// We do NOT rely on the target app's own word-left (⌥←) semantics: apps disagree
    /// about word boundaries (Cocoa vs. Chromium/Electron vs. VS Code), and all of them
    /// treat `,` `.` `;` `'` `[` `]` as separators even though in the other layout those
    /// keys are letters (б ю ж э х ъ). Instead:
    ///   1. select to line start (⌘⇧←) and copy the text before the caret;
    ///   2. let `locateWord` decide which trailing part of it is the word;
    ///   3. re-select exactly that many characters (→ then ⇧← × N) and verify by copying;
    ///   4. convert and paste.
    func selectAndReplaceLastWord(
        locateWord: (String) -> String?,
        convert: (String) -> String?
    ) -> SmartSelectionResult {
        let savedContents = savePasteboard()
        
        NSLog("[LangSwitcher] selectAndReplaceLastWord: selecting to line start...")
        simulateSelectToLineStart()
        usleep(150_000) // give the target app (esp. Electron) time to apply the selection
        
        guard let line = copySelectionText() else {
            NSLog("[LangSwitcher] selectAndReplaceLastWord: nothing before the caret, deselecting")
            simulateRightArrow()
            restorePasteboard(savedContents)
            return .nothingCopied
        }
        
        guard let word = locateWord(line), !word.isEmpty, word.count <= maxLastWordLength else {
            NSLog("[LangSwitcher] selectAndReplaceLastWord: no word found in '\(line)', deselecting")
            simulateRightArrow()
            restorePasteboard(savedContents)
            return .notConverted
        }
        
        // Narrow the selection from "whole line" to just the word.
        if word != line {
            NSLog("[LangSwitcher] selectAndReplaceLastWord: re-selecting last \(word.count) chars")
            simulateRightArrow() // collapse to the caret position (selection end)
            usleep(50_000)
            for _ in 0..<word.count {
                simulateSelectCharLeft()
            }
            usleep(120_000)
            
            guard let verified = copySelectionText(),
                  Self.normalizedForComparison(verified) == Self.normalizedForComparison(word) else {
                NSLog("[LangSwitcher] selectAndReplaceLastWord: selection mismatch, aborting without changes")
                simulateRightArrow()
                restorePasteboard(savedContents)
                return .notConverted
            }
        }
        
        NSLog("[LangSwitcher] selectAndReplaceLastWord: word = '\(word)'")
        
        guard let convertedText = convert(word) else {
            NSLog("[LangSwitcher] selectAndReplaceLastWord: converter returned nil, deselecting")
            simulateRightArrow()
            restorePasteboard(savedContents)
            return .notConverted
        }
        
        NSLog("[LangSwitcher] selectAndReplaceLastWord: pasting converted = '\(convertedText)'")
        pasteAndScheduleRestore(convertedText, saved: savedContents)
        return .converted
    }
    
    /// Copy the current selection (⌘C) and put the user's clipboard back. Nil if nothing is selected.
    func readSelectedText() -> String? {
        let savedContents = savePasteboard()
        let text = copySelectionText()
        restorePasteboard(savedContents)
        return text
    }
    
    // MARK: - Typed Text Replacement (no selection)
    
    /// Replace the end of the text before the caret without selecting anything:
    /// Backspace × `deleteCount`, then paste `insertText`. This is the only method that
    /// works in terminals, and the fastest one elsewhere.
    func replaceBeforeCaret(_ plan: ReplacementPlan) {
        let savedContents = savePasteboard()
        NSLog("[LangSwitcher] replaceBeforeCaret: ⌫ × \(plan.deleteCount), insert '\(plan.insertText)'")
        for _ in 0..<plan.deleteCount {
            simulateKeystroke(virtualKey: TypingBuffer.backspaceKeyCode)
            usleep(2_000)
        }
        usleep(60_000) // let the app (esp. Electron, terminals) process the deletions first
        pasteAndScheduleRestore(plan.insertText, saved: savedContents)
    }
    
    /// What the focused text field reports through the Accessibility API.
    enum FocusedTextState: Equatable {
        /// The user has selected `length` UTF-16 units of text.
        case selection(length: Int)
        /// No selection; up to `maxLookBehind` characters before the caret.
        case caret(textBefore: String)
    }
    
    /// The UI element with keyboard focus (in Ghostty: the terminal surface of the active split/tab).
    static func focusedElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.1)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef = focusedRef,
              CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return nil
        }
        return (focusedRef as! AXUIElement)
    }
    
    /// Read the selection or the text just before the caret of the focused element, without
    /// touching the keyboard or the clipboard. Nil if the app does not expose it (most Electron
    /// apps, some custom views). Never use this for terminals: Ghostty, for example, reports the
    /// whole screen as one text area with the caret at position 0.
    static func focusedTextState(maxLookBehind: Int) -> FocusedTextState? {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, 0.25)
        
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef = focusedRef,
              CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return nil
        }
        let focused = focusedRef as! AXUIElement
        AXUIElementSetMessagingTimeout(focused, 0.25)
        
        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, &rangeRef) == .success,
              let rangeRef = rangeRef,
              CFGetTypeID(rangeRef) == AXValueGetTypeID() else {
            return nil
        }
        var selected = CFRange()
        guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &selected), selected.location >= 0 else {
            return nil
        }
        if selected.length > 0 {
            return .selection(length: selected.length)
        }
        
        let start = max(0, selected.location - maxLookBehind)
        var lookBehind = CFRange(location: start, length: selected.location - start)
        if lookBehind.length == 0 {
            return .caret(textBefore: "")
        }
        guard let rangeValue = AXValueCreate(.cfRange, &lookBehind) else { return nil }
        var textRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
                focused, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &textRef) == .success,
              let text = textRef as? String else {
            return nil
        }
        return .caret(textBefore: text)
    }
    
    /// Browsers/Electron may turn spaces into NBSP and CRLF into LF when copying.
    static func normalizedForComparison(_ text: String) -> String {
        String(text.map { $0.isWhitespace ? " " : $0 })
    }
    
    // MARK: - Keyboard Simulation
    
    /// Helper: post a key event with modifiers.
    /// Uses .hidSystemState to avoid interference with current keyboard state
    /// (e.g., if Shift is still physically held from double-shift trigger).
    private func postKeyEvent(virtualKey: CGKeyCode, keyDown: Bool, modifiers: CGEventFlags = []) {
        // Use .hidSystemState instead of .combinedSessionState to create events
        // independent of the current modifier state (avoids Shift bleed from double-tap)
        let source = CGEventSource(stateID: .hidSystemState)
        
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: keyDown) else {
            NSLog("[LangSwitcher] ERROR: Failed to create CGEvent (key=\(virtualKey), down=\(keyDown))")
            return
        }
        
        // Set flags explicitly — this overrides any current keyboard state
        event.flags = modifiers
        // Tag the event so the TypingMonitor does not mistake it for the user's typing.
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventMarker)
        event.post(tap: .cgAnnotatedSessionEventTap)
        
        NSLog("[LangSwitcher] Posted key event: key=0x\(String(virtualKey, radix: 16)), down=\(keyDown), mods=\(modifiers.rawValue)")
    }
    
    /// Value stored in `eventSourceUserData` of every key event LangSwitcher posts ("LSWT").
    static let syntheticEventMarker: Int64 = 0x4C53_5754
    
    /// True for key events posted by LangSwitcher itself.
    static func isSynthetic(_ event: NSEvent) -> Bool {
        event.cgEvent?.getIntegerValueField(.eventSourceUserData) == syntheticEventMarker
    }
    
    /// Simulate a full keystroke (key down + key up) with modifiers
    private func simulateKeystroke(virtualKey: CGKeyCode, modifiers: CGEventFlags = []) {
        postKeyEvent(virtualKey: virtualKey, keyDown: true, modifiers: modifiers)
        postKeyEvent(virtualKey: virtualKey, keyDown: false, modifiers: modifiers)
    }
    
    private func simulateCopy() {
        NSLog("[LangSwitcher] Simulating ⌘C...")
        simulateKeystroke(virtualKey: 0x08, modifiers: .maskCommand) // C key
    }
    
    private func simulatePaste() {
        NSLog("[LangSwitcher] Simulating ⌘V...")
        simulateKeystroke(virtualKey: 0x09, modifiers: .maskCommand) // V key
    }
    
    /// Simulate Cmd+Shift+Left to select from cursor to start of line
    private func simulateSelectToLineStart() {
        NSLog("[LangSwitcher] Simulating ⌘⇧←...")
        simulateKeystroke(virtualKey: 0x7B, modifiers: [.maskShift, .maskCommand]) // Left arrow + Cmd+Shift
    }
    
    /// Simulate Shift+Left to extend the selection by one character to the left
    private func simulateSelectCharLeft() {
        simulateKeystroke(virtualKey: 0x7B, modifiers: .maskShift) // Left arrow + Shift
    }
    
    /// Simulate Right arrow to deselect (move cursor to end of selection)
    private func simulateRightArrow() {
        NSLog("[LangSwitcher] Simulating →...")
        simulateKeystroke(virtualKey: 0x7C) // Right arrow, no modifiers
    }
    
    // MARK: - Copy Selection
    
    /// Copy the current selection with ⌘C and return its plain text.
    /// Returns nil if nothing was copied — or if the app copied the *current line*
    /// because the selection was empty (VS Code / Cursor do this by default), which
    /// would otherwise be mistaken for a real selection and pasted back as junk.
    private func copySelectionText() -> String? {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let copyBase = pasteboard.changeCount
        simulateCopy()
        waitForPasteboardChange(since: copyBase, timeout: 0.5)
        
        guard let text = pasteboard.string(forType: .string), !text.isEmpty else {
            return nil
        }
        let isLineCopy = Self.isEmptySelectionLineCopy(pasteboard.pasteboardItems ?? [])
        Self.markAsHistoryIgnored(pasteboard)
        if isLineCopy {
            NSLog("[LangSwitcher] copySelectionText: app copied the current line (empty selection), ignoring")
            return nil
        }
        return text
    }
    
    /// VS Code (Monaco) attaches `{"isFromEmptySelection":true,...}` as clipboard
    /// metadata when ⌘C was pressed with no selection. Chromium stores such custom
    /// data in `org.chromium.web-custom-data`, with strings encoded as UTF-16.
    static func isEmptySelectionLineCopy(_ items: [NSPasteboardItem]) -> Bool {
        for item in items {
            for type in item.types {
                guard let data = item.data(forType: type) else { continue }
                if containsEmptySelectionMarker(data) { return true }
            }
        }
        return false
    }
    
    static func containsEmptySelectionMarker(_ data: Data) -> Bool {
        let marker = "isFromEmptySelection\":true"
        for encoding in [String.Encoding.utf16LittleEndian, .utf8] {
            if let needle = marker.data(using: encoding), data.range(of: needle) != nil {
                return true
            }
        }
        return false
    }
    
    // MARK: - Pasteboard Save/Restore
    
    /// Put converted text on the pasteboard, press ⌘V and restore the user's
    /// clipboard later — but only if nobody changed the pasteboard meanwhile.
    private func pasteAndScheduleRestore(_ text: String, saved: [NSPasteboardItem]) {
        let ourChangeCount = Self.writeTransientString(text, to: NSPasteboard.general)
        simulatePaste()
        
        pendingSnapshot = saved
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.pendingRestore = nil
            self.pendingSnapshot = nil
            // The user (or another app) copied something new — don't clobber it.
            guard NSPasteboard.general.changeCount == ourChangeCount else {
                NSLog("[LangSwitcher] Pasteboard changed since paste, skipping restore")
                return
            }
            self.restorePasteboard(saved)
        }
        pendingRestore = work
        DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay, execute: work)
    }
    
    /// Poll until the target app has written to the pasteboard (⌘C processed).
    private func waitForPasteboardChange(since base: Int, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        while NSPasteboard.general.changeCount == base && Date() < deadline {
            usleep(10_000)
        }
        // Small grace period: some apps write several types one after another.
        usleep(20_000)
    }
    
    /// Snapshot the user's clipboard (all items, all types, as raw data).
    /// If a previous conversion hasn't restored the clipboard yet, the
    /// pasteboard currently holds *our* converted text — so cancel that
    /// restore and reuse its snapshot as the real original.
    private func savePasteboard() -> [NSPasteboardItem] {
        if let work = pendingRestore, let snapshot = pendingSnapshot {
            work.cancel()
            pendingRestore = nil
            pendingSnapshot = nil
            return snapshot
        }
        return NSPasteboard.general.pasteboardItems?.map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        } ?? []
    }
    
    private func restorePasteboard(_ items: [NSPasteboardItem]) {
        Self.restore(items, to: NSPasteboard.general)
    }
    
    // MARK: - Clipboard History Hygiene
    
    /// Pasteboard types that clipboard managers (Maccy, Alfred, Paste, …) honour as
    /// "don't record this" — see http://nspasteboard.org. Everything LangSwitcher puts on
    /// the pasteboard is an implementation detail (converted text, the user's own clipboard
    /// being put back) and must not pollute the clipboard history.
    static let historyIgnoredTypes: [NSPasteboard.PasteboardType] = [
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
        NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"),
    ]
    
    /// Replace the pasteboard contents with `text`, flagged so clipboard managers skip it.
    /// Returns the pasteboard change count after the write.
    @discardableResult
    static func writeTransientString(_ text: String, to pasteboard: NSPasteboard) -> Int {
        pasteboard.declareTypes([.string] + historyIgnoredTypes, owner: nil)
        pasteboard.setString(text, forType: .string)
        for type in historyIgnoredTypes { pasteboard.setString("", forType: type) }
        return pasteboard.changeCount
    }
    
    /// Put the user's original clipboard back, flagged so clipboard managers don't record
    /// it again (it is already in their history from when the user copied it).
    static func restore(_ items: [NSPasteboardItem], to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        guard let first = items.first else { return }
        for type in historyIgnoredTypes {
            first.setString("", forType: type)
        }
        pasteboard.writeObjects(items)
    }
    
    /// Flag whatever another app just copied for us (⌘C of the word/line) as transient,
    /// shrinking the window in which a clipboard manager could record it.
    static func markAsHistoryIgnored(_ pasteboard: NSPasteboard) {
        pasteboard.addTypes(historyIgnoredTypes, owner: nil)
        for type in historyIgnoredTypes { pasteboard.setString("", forType: type) }
    }
}
