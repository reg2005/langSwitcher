import Foundation
import AppKit
import ApplicationServices
import Carbon

// MARK: - Typing Monitor
// Feeds the TypingBuffer from global keyboard/mouse events and resets it whenever we lose
// track of what is before the caret (click in a text field, app switch, secure input).

final class TypingMonitor {

    private(set) var buffer = TypingBuffer()
    private var selection = SelectionGestureTracker()
    /// Terminals: the focused element (Ghostty surface = one split/tab) the buffer was typed into.
    private var bufferOwner: AXUIElement?

    /// Returns true for the conversion hotkey's own keyDown, which must not touch the buffer
    /// (a ⌘/⌥/⌃ shortcut would otherwise reset it right before the conversion runs).
    var isHotkeyEvent: ((_ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags) -> Bool)?

    private var keyMonitor: Any?
    private var mouseMonitor: Any?
    private var otherMouseMonitor: Any?
    private var activationObserver: NSObjectProtocol?
    private var secureInputTimer: Timer?

    deinit {
        stop()
    }

    func start() {
        stop()
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handleKeyDown(event)
        }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            self?.handleLeftMouse(event)
        }
        // Right/middle click: context menus (Paste …) can change the text anywhere.
        otherMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            self?.reset()
        }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.reset()
        }
        // While secure input is on (password fields, a terminal's "Secure Keyboard Entry")
        // we receive no keys at all, so whatever is in the buffer goes stale.
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, !self.buffer.isEmpty, IsSecureEventInputEnabled() else { return }
            self.reset()
        }
        RunLoop.main.add(timer, forMode: .common)
        secureInputTimer = timer
    }

    func stop() {
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        if let m = mouseMonitor { NSEvent.removeMonitor(m); mouseMonitor = nil }
        if let m = otherMouseMonitor { NSEvent.removeMonitor(m); otherMouseMonitor = nil }
        if let o = activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(o)
            activationObserver = nil
        }
        secureInputTimer?.invalidate()
        secureInputTimer = nil
        reset()
    }

    /// The buffer text, or nil if it cannot be trusted right now.
    var trustedText: String? {
        if IsSecureEventInputEnabled() {
            reset()
            return nil
        }
        return buffer.isEmpty ? nil : buffer.text
    }

    /// Terminals: a drag or double click happened since the last typing, so there may be a
    /// mouse selection to convert.
    var mayHaveMouseSelection: Bool {
        selection.mayHaveSelection
    }

    func reset() {
        buffer.reset()
        selection.reset()
        bufferOwner = nil
    }

    /// Keep the buffer in step with a replacement LangSwitcher made itself.
    func didReplace(_ plan: ReplacementPlan) {
        buffer.apply(plan)
        selection.reset()
    }

    private var frontmostIsTerminal: Bool {
        TargetApp.kind(bundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier) == .terminal
    }

    private func handleKeyDown(_ event: NSEvent) {
        // Backspace/⌘C/⌘V/arrows that LangSwitcher posts itself.
        if AccessibilityService.isSynthetic(event) { return }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if isHotkeyEvent?(event.keyCode, mods) == true { return }
        let action = TypingBuffer.action(keyCode: event.keyCode, modifiers: mods, characters: event.characters)
        if action != .ignore {
            selection.keyTyped()
        }
        let wasEmpty = buffer.isEmpty
        buffer.apply(action)
        if buffer.isEmpty {
            bufferOwner = nil
        } else if wasEmpty, frontmostIsTerminal {
            bufferOwner = AccessibilityService.focusedElement()
        }
    }

    private func handleLeftMouse(_ event: NSEvent) {
        guard frontmostIsTerminal else {
            // In a text field a click moves the caret somewhere we cannot see.
            if event.type == .leftMouseDown { reset() }
            return
        }
        // In a terminal a click or a drag selects screen text and leaves the caret alone
        // (except Ghostty's click-to-move at a shell prompt, see README). Only a click that
        // moved focus to another split or tab makes the buffer belong to someone else.
        switch event.type {
        case .leftMouseDown:
            selection.mouseDown()
        case .leftMouseDragged:
            selection.mouseDragged()
        case .leftMouseUp:
            selection.mouseUp(clickCount: event.clickCount)
            if !buffer.isEmpty {
                let focused = AccessibilityService.focusedElement()
                if let owner = bufferOwner, let focused = focused, !CFEqual(owner, focused) {
                    NSLog("[LangSwitcher] TypingMonitor: focus moved to another terminal surface, resetting")
                    buffer.reset()
                    bufferOwner = nil
                }
            }
        default:
            break
        }
    }
}
