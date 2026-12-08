import Carbon
import SnipZLCore
import Testing

private struct MockSystemHotKeyProvider: SystemHotKeyProviding {
    let entries: [SystemSymbolicHotKey]

    func enabledSystemHotKeys() -> [SystemSymbolicHotKey] {
        entries
    }
}

@Suite("HotkeyConflictDetector Tests")
struct HotkeyConflictDetectorTests {
    @Test("Canonical display string orders modifiers as ⌃⌥⇧⌘")
    func canonicalModifierOrder() {
        let combo = KeyCombo(
            keyCode: UInt32(kVK_ANSI_A),
            modifiers: [.command, .shift, .option, .control]
        )
        #expect(combo.displayString == "⌃⌥⇧⌘A")
    }

    @Test("L0 rejects bare letters, shift-only letters, bare Esc, and critical OS keys")
    func rejectsInvalidAndCriticalCombos() {
        let detector = HotkeyConflictDetector(systemHotKeyProvider: MockSystemHotKeyProvider(entries: []))

        let bareA = KeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: [])
        #expect(detector.evaluate(combo: bareA, for: .captureArea, existingBindings: [:]).first?.level == .blocking)

        let shiftA = KeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: .shift)
        #expect(detector.evaluate(combo: shiftA, for: .captureArea, existingBindings: [:]).first?.level == .blocking)

        let bareEsc = KeyCombo(keyCode: UInt32(kVK_Escape), modifiers: [])
        #expect(detector.evaluate(combo: bareEsc, for: .captureArea, existingBindings: [:]).first?.level == .blocking)

        let cmdQ = KeyCombo(keyCode: UInt32(kVK_ANSI_Q), modifiers: .command)
        #expect(detector.evaluate(combo: cmdQ, for: .captureArea, existingBindings: [:]).first?.level == .blocking)

        // Standalone function keys should be allowed
        let bareF6 = KeyCombo(keyCode: UInt32(kVK_F6), modifiers: [])
        #expect(detector.evaluate(combo: bareF6, for: .captureArea, existingBindings: [:]).isEmpty)
    }

    @Test("L1 detects in-app duplicate hotkey and identifies conflicting action")
    func detectsInAppDuplicate() {
        let detector = HotkeyConflictDetector(systemHotKeyProvider: MockSystemHotKeyProvider(entries: []))
        let optA = KeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: .option)
        let existing: [HotkeyAction: KeyCombo] = [.captureArea: optA]

        // Same combo on a different action triggers blocking L1 issue
        let issues = detector.evaluate(combo: optA, for: .toggleRecording, existingBindings: existing)
        #expect(issues.count == 1)
        #expect(issues.first?.source == .inAppDuplicate)
        #expect(issues.first?.level == .blocking)
        #expect(issues.first?.conflictingAction == .captureArea)

        // Same combo on the same action is not self-conflicting
        let selfIssues = detector.evaluate(combo: optA, for: .captureArea, existingBindings: existing)
        #expect(selfIssues.isEmpty)
    }

    @Test("L2 detects dynamically enabled macOS symbolic hotkey")
    func detectsSystemSymbolicHotKey() {
        let cmdShift4 = KeyCombo(keyCode: UInt32(kVK_ANSI_4), modifiers: [.command, .shift])
        let provider = MockSystemHotKeyProvider(entries: [
            SystemSymbolicHotKey(combo: cmdShift4, label: "macOS 系统「截取所选区域」")
        ])
        let detector = HotkeyConflictDetector(systemHotKeyProvider: provider)

        let issues = detector.evaluate(combo: cmdShift4, for: .captureArea, existingBindings: [:])
        #expect(issues.contains { $0.source == .systemSymbolicHotKey && $0.level == .warning })
    }

    @Test("L3 warns on common editing shortcuts like ⌘C")
    func warnsOnCommonEditingShortcuts() {
        let detector = HotkeyConflictDetector(systemHotKeyProvider: MockSystemHotKeyProvider(entries: []))
        let cmdC = KeyCombo(keyCode: UInt32(kVK_ANSI_C), modifiers: .command)

        let issues = detector.evaluate(combo: cmdC, for: .captureArea, existingBindings: [:])
        #expect(issues.contains { $0.source == .commonApplicationShortcut && $0.level == .warning })
    }

    @Test("Live macOS CopySymbolicHotKeys inspector runs cleanly")
    func liveSymbolicInspectorSmokeTest() {
        let inspector = SymbolicHotKeyInspector()
        let hotKeys = inspector.enabledSystemHotKeys()
        // Should return an array cleanly without crashing on macOS 15+
        #expect(hotKeys.count >= 0)
    }
}
