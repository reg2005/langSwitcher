import Cocoa
import SwiftUI
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    
    let settingsManager = SettingsManager.shared
    let conversionLogStore = ConversionLogStore.shared
    private var statusBarController: StatusBarController?
    private let hotkeyManager = HotkeyManager()
    private let accessibilityService = AccessibilityService()
    private let typingMonitor = TypingMonitor()
    private lazy var textConverter = TextConverter(settingsManager: settingsManager)
    
    private var l10n: LocalizationManager { LocalizationManager.shared }
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSLog("[LangSwitcher] App launched. Bundle: \(Bundle.main.bundlePath)")
        NSLog("[LangSwitcher] Executable: \(Bundle.main.executablePath ?? "unknown")")
        NSLog("[LangSwitcher] PID: \(ProcessInfo.processInfo.processIdentifier)")
        
        // Setup status bar
        statusBarController = StatusBarController(settingsManager: settingsManager)
        statusBarController?.onConvertAction = { [weak self] in
            self?.performConversion()
        }
        
        // Register hotkey
        registerHotkey()
        
        // Remember typed text for selection-free conversion (terminals and fast path)
        typingMonitor.start()
        
        // Check accessibility permissions and log status
        let trusted = AccessibilityService.hasAccessibilityPermission
        NSLog("[LangSwitcher] Initial AXIsProcessTrusted = \(trusted)")
        if !trusted {
            NSLog("[LangSwitcher] Requesting accessibility permission prompt...")
            AccessibilityService.requestAccessibilityPermission()
        }
        
        // Request notification permissions
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        
        // Listen for settings changes to re-register hotkey
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(hotkeySettingsChanged),
            name: .hotkeySettingsChanged,
            object: nil
        )
    }
    
    // MARK: - Hotkey Registration
    
    func registerHotkey() {
        if settingsManager.useDoubleShift {
            typingMonitor.isHotkeyEvent = nil
        } else {
            let hotkeyCode = settingsManager.hotkeyKeyCode
            let hotkeyMods = settingsManager.hotkeyModifierFlags.intersection(.deviceIndependentFlagsMask)
            typingMonitor.isHotkeyEvent = { keyCode, modifiers in
                keyCode == hotkeyCode && modifiers == hotkeyMods
            }
        }
        
        if settingsManager.useDoubleShift {
            hotkeyManager.registerDoubleShift { [weak self] in
                Task { @MainActor in
                    self?.performConversion()
                }
            }
        } else {
            hotkeyManager.register(
                keyCode: settingsManager.hotkeyKeyCode,
                modifiers: settingsManager.hotkeyModifierFlags
            ) { [weak self] in
                Task { @MainActor in
                    self?.performConversion()
                }
            }
        }
    }
    
    @objc private func hotkeySettingsChanged() {
        registerHotkey()
    }
    
    // MARK: - Core Conversion Logic
    
    /// Track whether we've already shown the permission alert this session
    private var hasShownPermissionAlert = false
    
    /// Conversion order:
    /// - terminal: only the typing buffer (keyboard selection does not exist there, and ⌘V of a
    ///   mouse selection would append text instead of replacing it);
    /// - other apps: the typing buffer, if the Accessibility API confirms it matches the text
    ///   before the caret; otherwise the selection-based methods (⌘C, then ⌘⇧←);
    /// - VS Code family: the selection-based methods; if nothing at all could be selected before
    ///   the caret (the integrated terminal), the typing buffer.
    func performConversion() {
        let hasPerm = AccessibilityService.hasAccessibilityPermission
        NSLog("[LangSwitcher] performConversion() called, hasAccessibilityPermission=\(hasPerm)")
        
        if !hasPerm {
            NSLog("[LangSwitcher] AXIsProcessTrusted=false. Will attempt conversion anyway (CGEvent may work with Input Monitoring).")
            if !hasShownPermissionAlert {
                hasShownPermissionAlert = true
                NSLog("[LangSwitcher] TIP: If conversion doesn't work, remove the app from Accessibility list in System Settings and re-add it. Also check Input Monitoring.")
            }
        }
        
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let kind = TargetApp.kind(bundleID: bundleID)
        NSLog("[LangSwitcher] performConversion: frontmost=\(bundleID ?? "nil"), kind=\(kind)")
        
        if kind == .terminal {
            if performTerminalSelectionConversion() { return }
            if !performTypedTextConversion(verifyAgainst: nil) {
                NSLog("[LangSwitcher] Terminal: nothing to convert in the typed text")
            }
            return
        }
        
        if let typed = typingMonitor.trustedText,
           settingsManager.smartConversionMode != .disabled,
           case .caret(let textBefore)? = AccessibilityService.focusedTextState(maxLookBehind: typed.utf16.count + 1),
           performTypedTextConversion(verifyAgainst: textBefore) {
            return
        }
        
        // Try clipboard-based approach first (works when text is selected)
        var capturedInput: String?
        var capturedOutput: String?
        var capturedTargetLayout: String?
        let success = accessibilityService.getAndReplaceSelectedText { [weak self] (text: String) -> String? in
            NSLog("[LangSwitcher] getAndReplaceSelectedText got text: '\(text)' (len=\(text.count))")
            capturedInput = text
            if let info = self?.textConverter.convertSelectedTextWithInfo(text) {
                capturedOutput = info.text
                capturedTargetLayout = info.targetLayoutID
                NSLog("[LangSwitcher] convertSelectedText returned: \(info.text)")
                return info.text
            }
            NSLog("[LangSwitcher] convertSelectedText returned: nil")
            return nil
        }
        
        if success {
            NSLog("[LangSwitcher] Direct conversion succeeded")
            typingMonitor.reset()
            finishConversion(input: capturedInput, output: capturedOutput, targetLayoutID: capturedTargetLayout, mode: "direct")
        } else {
            NSLog("[LangSwitcher] No selected text, trying smart conversion after short delay...")
            usleep(50_000) // 50ms
            performSmartConversion(kind: kind)
        }
    }
    
    /// Terminal + mouse selection of a piece of the text typed in this line: rewrite the line
    /// from the start of the selection to the caret. Only when the selected piece occurs in the
    /// typed text exactly once.
    private func performTerminalSelectionConversion() -> Bool {
        guard typingMonitor.mayHaveMouseSelection, let typed = typingMonitor.trustedText else { return false }
        guard let rawSelection = accessibilityService.readSelectedText() else {
            NSLog("[LangSwitcher] terminal selection: nothing selected")
            return false
        }
        let selection = rawSelection.trimmingCharacters(in: .newlines)
        guard let info = textConverter.convertSelectedTextWithInfo(selection) else {
            NSLog("[LangSwitcher] terminal selection: nothing to convert in '\(selection)'")
            return false
        }
        guard let plan = ReplacementPlan.replacing(selection: selection, with: info.text, in: typed) else {
            NSLog("[LangSwitcher] terminal selection: '\(selection)' is not found exactly once in the typed text '\(typed)'")
            return false
        }
        NSLog("[LangSwitcher] terminal selection: '\(selection)' → '\(info.text)'")
        accessibilityService.replaceBeforeCaret(plan)
        typingMonitor.didReplace(plan)
        finishConversion(input: selection, output: info.text, targetLayoutID: info.targetLayoutID, mode: "direct")
        return true
    }
    
    /// Convert what the user has just typed (TypingBuffer) by Backspace × N + paste, without
    /// selecting anything. `textBeforeCaret` is what the app reports before the caret; when given,
    /// the buffer must agree with it, otherwise nothing is done. Nil means it cannot be checked
    /// (terminals, the VS Code integrated terminal). Returns true if text was replaced.
    @discardableResult
    private func performTypedTextConversion(verifyAgainst textBeforeCaret: String?) -> Bool {
        let mode = settingsManager.smartConversionMode
        guard mode != .disabled else { return false }
        guard let typed = typingMonitor.trustedText else {
            NSLog("[LangSwitcher] typed: buffer is empty or cannot be trusted")
            return false
        }
        guard let replacement = textConverter.typedTextReplacement(for: typed, mode: mode) else {
            NSLog("[LangSwitcher] typed: nothing to convert in '\(typed)'")
            return false
        }
        if let textBeforeCaret = textBeforeCaret,
           !TypingBuffer.matches(
               textBeforeCaret: textBeforeCaret,
               buffer: typed,
               deleteCount: replacement.plan.deleteCount,
               requireLineStart: mode == .greedyLine
           ) {
            NSLog("[LangSwitcher] typed: buffer '\(typed)' does not match the text before the caret, falling back")
            return false
        }
        
        NSLog("[LangSwitcher] typed: '\(replacement.input)' → '\(replacement.output)'")
        accessibilityService.replaceBeforeCaret(replacement.plan)
        typingMonitor.didReplace(replacement.plan)
        let logMode = mode == .greedyLine ? "greedyLine" : "lastWord"
        finishConversion(input: replacement.input, output: replacement.output,
                         targetLayoutID: replacement.targetLayoutID, mode: logMode)
        return true
    }
    
    /// When no text is selected, use the configured smart conversion mode
    private func performSmartConversion(kind: TargetAppKind) {
        let mode = settingsManager.smartConversionMode
        NSLog("[LangSwitcher] performSmartConversion() mode=\(mode.displayName)")
        
        let result: AccessibilityService.SmartSelectionResult
        switch mode {
        case .disabled:
            NSLog("[LangSwitcher] Smart conversion is disabled")
            return
            
        case .lastWord:
            result = performLastWordConversion()
            
        case .greedyLine:
            result = performGreedyLineConversion()
        }
        
        // In the VS Code integrated terminal ⌘⇧← selects nothing: use the typed text instead.
        if result == .nothingCopied && kind == .codeEditor {
            NSLog("[LangSwitcher] Nothing selectable before the caret in a code editor, trying typed text")
            performTypedTextConversion(verifyAgainst: nil)
        }
    }
    
    /// Last Word mode: select one word left, convert if it looks wrong
    private func performLastWordConversion() -> AccessibilityService.SmartSelectionResult {
        var capturedInput: String?
        var capturedOutput: String?
        var capturedTargetLayout: String?
        let result = accessibilityService.selectAndReplaceLastWord(
            locateWord: { [weak self] (line: String) -> String? in
                self?.textConverter.lastWordTail(in: line)
            },
            convert: { [weak self] (text: String) -> String? in
                guard let self = self else { return nil }
                NSLog("[LangSwitcher] lastWord got: '\(text)'")

                if self.textConverter.looksLikeWrongLayout(text) {
                    capturedInput = text
                    if let info = self.textConverter.convertSelectedTextWithInfo(text) {
                        capturedOutput = info.text
                        capturedTargetLayout = info.targetLayoutID
                        return info.text
                    }
                }
                return nil
            }
        )
        
        if result == .converted {
            typingMonitor.reset()
            finishConversion(input: capturedInput, output: capturedOutput, targetLayoutID: capturedTargetLayout, mode: "lastWord")
        }
        return result
    }
    
    /// Greedy Line mode: select to line start, find boundary, convert wrong-layout tail
    private func performGreedyLineConversion() -> AccessibilityService.SmartSelectionResult {
        var capturedInput: String?
        var capturedOutput: String?
        var capturedTargetLayout: String?
        let result = accessibilityService.selectLineAndReplace { [weak self] (lineText: String) -> String? in
            guard let self = self else { return nil }
            NSLog("[LangSwitcher] greedyLine got line: '\(lineText)' (len=\(lineText.count))")
            
            capturedInput = lineText
            // Use convertLineGreedyWithInfo to capture target layout
            let result = self.textConverter.convertLineGreedyWithInfo(lineText)
            capturedOutput = result?.text
            capturedTargetLayout = result?.targetLayoutID
            return result?.text
        }
        
        if result == .converted {
            typingMonitor.reset()
            finishConversion(input: capturedInput, output: capturedOutput, targetLayoutID: capturedTargetLayout, mode: "greedyLine")
        }
        return result
    }
    
    /// Common bookkeeping after any successful conversion.
    private func finishConversion(input: String?, output: String?, targetLayoutID: String?, mode: String) {
        settingsManager.incrementConversionCount()
        logConversion(input: input, output: output, mode: mode)
        switchLayoutIfNeeded(targetLayoutID: targetLayoutID, conversionOccurred: true)
        playFeedback()
        showConversionNotification(input: input, output: output)
    }
    
    // MARK: - Conversion Logging
    
    private func logConversion(input: String?, output: String?, mode: String) {
        guard settingsManager.loggingEnabled else { return }
        guard let input = input, let output = output else { return }
        
        let layouts = settingsManager.enabledLayouts
        let layoutIDs = layouts.map(\.id)
        
        let sourceLayout = LayoutMapper.detectSourceLayout(text: input, candidateLayouts: layoutIDs) ?? "unknown"
        let targetLayout = layouts.first(where: { $0.id != sourceLayout })?.id ?? "unknown"
        
        conversionLogStore.log(
            inputText: input,
            outputText: output,
            sourceLayout: sourceLayout,
            targetLayout: targetLayout,
            conversionMode: mode
        )
        
        // Trim old entries if max is set
        let maxEntries = settingsManager.logMaxEntries
        if maxEntries > 0 {
            conversionLogStore.trimToMaxEntries(maxEntries)
        }
    }
    
    // MARK: - Layout Switch
    
    /// Switch system keyboard layout to the target after conversion, based on user's setting.
    private func switchLayoutIfNeeded(targetLayoutID: String?, conversionOccurred: Bool) {
        guard let targetLayoutID = targetLayoutID else { return }
        
        switch settingsManager.layoutSwitchMode {
        case .always:
            KeyboardLayoutDetector.switchToLayout(targetLayoutID)
        case .ifLastWordConverted, .ifAnyWordConverted:
            if conversionOccurred {
                KeyboardLayoutDetector.switchToLayout(targetLayoutID)
            }
        }
    }
    
    // MARK: - Notifications
    
    /// Show a macOS notification about the conversion result.
    private func showConversionNotification(input: String?, output: String?) {
        guard settingsManager.showNotifications else { return }
        guard let input = input, let output = output else { return }
        
        let content = UNMutableNotificationContent()
        content.title = "LangSwitcher"
        content.body = "\(input) → \(output)"
        content.sound = nil // Sound is handled separately by playSounds setting
        
        let request = UNNotificationRequest(
            identifier: UUID().uuidString,
            content: content,
            trigger: nil
        )
        
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                NSLog("[LangSwitcher] Failed to show notification: \(error)")
            }
        }
    }
    
    // MARK: - Feedback
    
    private func playFeedback() {
        if settingsManager.playSounds {
            NSSound(named: .init("Tink"))?.play()
        }
    }
    
    private func showAccessibilityAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = l10n.t("alert.accessibilityTitle")
        alert.informativeText = l10n.t("alert.accessibilityMessage")
        alert.alertStyle = .warning
        alert.addButton(withTitle: l10n.t("alert.openSystemSettings"))
        alert.addButton(withTitle: l10n.t("alert.continueAnyway"))
        
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}

// MARK: - Notification Names

extension Notification.Name {
    static let hotkeySettingsChanged = Notification.Name("hotkeySettingsChanged")
}
