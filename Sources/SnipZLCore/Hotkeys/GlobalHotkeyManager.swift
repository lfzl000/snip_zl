import Carbon
import Foundation

/// Outcome of attempting to assign or update a hotkey binding.
public enum HotkeyUpdateOutcome: Sendable, Equatable {
    case applied(warnings: [HotkeyConflictIssue])
    case blocked(issues: [HotkeyConflictIssue])
}

/// Zero-Accessibility global hotkey manager backed by Carbon `RegisterEventHotKey`.
@MainActor
public final class GlobalHotkeyManager: ObservableObject {
    private static let signature: OSType = 0x534E5A4C // "SNZL"
    private static let storageKey = "hotkeys.bindings.v1"

    @Published public private(set) var bindings: [HotkeyAction: KeyCombo] = [:]
    @Published public private(set) var statuses: [HotkeyAction: HotkeyRegistrationStatus] = [:]

    public var onActionTriggered: ((HotkeyAction) -> Void)?

    private let defaults: UserDefaults
    private let detector: HotkeyConflictDetector
    private var hotKeyRefs: [HotkeyAction: EventHotKeyRef] = [:]
    private var eventHandlerRef: EventHandlerRef?
    private var isRecordingActive: Bool = false

    public init(
        defaults: UserDefaults = .standard,
        detector: HotkeyConflictDetector = HotkeyConflictDetector()
    ) {
        self.defaults = defaults
        self.detector = detector
        self.bindings = Self.loadBindings(from: defaults)
        installCarbonEventHandler()
        reverifyAndRegisterAll()
    }

    deinit {
        // Explicit teardown is expected via `unregisterAll()` prior to termination.
    }

    public func binding(for action: HotkeyAction) -> KeyCombo? {
        bindings[action]
    }

    public func status(for action: HotkeyAction) -> HotkeyRegistrationStatus {
        statuses[action] ?? .unbound
    }

    /// Evaluates L0–L3 conflicts without mutating current bindings (used live during shortcut recording).
    public func previewConflicts(for combo: KeyCombo, action: HotkeyAction) -> [HotkeyConflictIssue] {
        detector.evaluate(combo: combo, for: action, existingBindings: bindings)
    }

    /// Updates or clears a hotkey binding, enforcing L0–L4 conflict detection and clean rollback.
    @discardableResult
    public func updateBinding(
        _ newCombo: KeyCombo?,
        for action: HotkeyAction,
        replaceInAppDuplicate: Bool = false
    ) -> HotkeyUpdateOutcome {
        guard let newCombo else {
            unregisterAction(action)
            bindings.removeValue(forKey: action)
            statuses[action] = .unbound
            persistBindings()
            return .applied(warnings: [])
        }

        var workingBindings = bindings
        var issues = detector.evaluate(combo: newCombo, for: action, existingBindings: workingBindings)

        let duplicateActions = issues.compactMap { issue -> HotkeyAction? in
            issue.source == .inAppDuplicate ? issue.conflictingAction : nil
        }

        if replaceInAppDuplicate, !duplicateActions.isEmpty {
            for dup in duplicateActions {
                unregisterAction(dup)
                workingBindings.removeValue(forKey: dup)
                statuses[dup] = .unbound
            }
            issues = detector.evaluate(combo: newCombo, for: action, existingBindings: workingBindings)
        }

        let blockingIssues = issues.filter { $0.level == .blocking }
        if !blockingIssues.isEmpty {
            return .blocked(issues: issues)
        }

        let warnings = issues.filter { $0.level == .warning }
        let previousCombo = bindings[action]

        // Temporarily unregister previous combo before probing/registering the new one.
        unregisterAction(action)

        if shouldCurrentlyRegister(action) {
            let status = registerCarbonHotKey(combo: newCombo, for: action)
            guard status == noErr else {
                // Roll back cleanly to previous working binding if L4 registration failed.
                if let previousCombo {
                    _ = registerCarbonHotKey(combo: previousCombo, for: action)
                }
                let failureIssue = detector.registrationFailureIssue(for: newCombo, osStatus: status)
                statuses[action] = .conflictFailed(failureIssue)
                return .blocked(issues: [failureIssue])
            }
            statuses[action] = .active(warnings: warnings)
        } else {
            // Session-scoped action (e.g. pauseRecording): probe registration transiently to validate L4 now,
            // then immediately release so it doesn't occupy a global key while idle.
            let probeStatus = probeCarbonAvailability(combo: newCombo, for: action)
            guard probeStatus == noErr else {
                let failureIssue = detector.registrationFailureIssue(for: newCombo, osStatus: probeStatus)
                statuses[action] = .conflictFailed(failureIssue)
                return .blocked(issues: [failureIssue])
            }
            statuses[action] = .standbySessionScoped(warnings: warnings)
        }

        bindings = workingBindings
        bindings[action] = newCombo
        persistBindings()
        return .applied(warnings: warnings)
    }

    /// Enables or disables recording-scoped hotkeys (like pause/resume) dynamically.
    public func setRecordingActive(_ active: Bool) {
        guard isRecordingActive != active else { return }
        isRecordingActive = active
        reverifyAndRegisterAll()
    }

    /// Re-validates all hotkeys against macOS L2 symbolic hotkeys and L4 Carbon registration.
    /// Safe to invoke on system wake or manual "重新检测".
    public func reverifyAndRegisterAll() {
        unregisterAll()

        for action in HotkeyAction.allCases {
            guard let combo = bindings[action] else {
                statuses[action] = .unbound
                continue
            }

            let issues = detector.evaluate(combo: combo, for: action, existingBindings: bindings)
            if let blocking = issues.first(where: { $0.level == .blocking }) {
                statuses[action] = .conflictFailed(blocking)
                continue
            }

            let warnings = issues.filter { $0.level == .warning }
            if shouldCurrentlyRegister(action) {
                let osStatus = registerCarbonHotKey(combo: combo, for: action)
                if osStatus == noErr {
                    statuses[action] = .active(warnings: warnings)
                } else {
                    statuses[action] = .conflictFailed(
                        detector.registrationFailureIssue(for: combo, osStatus: osStatus)
                    )
                }
            } else {
                let probeStatus = probeCarbonAvailability(combo: combo, for: action)
                if probeStatus == noErr {
                    statuses[action] = .standbySessionScoped(warnings: warnings)
                } else {
                    statuses[action] = .conflictFailed(
                        detector.registrationFailureIssue(for: combo, osStatus: probeStatus)
                    )
                }
            }
        }
    }

    /// Resets all shortcuts to PRD recommended defaults.
    public func resetDefaults() {
        unregisterAll()
        bindings = HotkeyAction.defaultBindings
        persistBindings()
        reverifyAndRegisterAll()
    }

    /// Releases all registered Carbon hotkeys (call on app termination).
    public func unregisterAll() {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
    }

    /// Total count of hotkeys currently in `.blocking` failure state.
    public var failedHotkeyCount: Int {
        statuses.values.filter { $0.severity == .blocking }.count
    }

    // MARK: - Private Carbon Plumbing

    private func shouldCurrentlyRegister(_ action: HotkeyAction) -> Bool {
        !action.isRecordingSessionScoped || isRecordingActive
    }

    private func unregisterAction(_ action: HotkeyAction) {
        if let existing = hotKeyRefs.removeValue(forKey: action) {
            UnregisterEventHotKey(existing)
        }
    }

    private func registerCarbonHotKey(combo: KeyCombo, for action: HotkeyAction) -> OSStatus {
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: action.carbonHotKeyID)
        let status = RegisterEventHotKey(
            combo.keyCode,
            combo.modifiers.carbonFlags,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRefs[action] = ref
        }
        return status
    }

    private func probeCarbonAvailability(combo: KeyCombo, for action: HotkeyAction) -> OSStatus {
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: action.carbonHotKeyID + 100)
        let status = RegisterEventHotKey(
            combo.keyCode,
            combo.modifiers.carbonFlags,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if let ref {
            UnregisterEventHotKey(ref)
        }
        return status
    }

    private func installCarbonEventHandler() {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let userData = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData -> OSStatus in
                guard let eventRef, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr, hotKeyID.signature == GlobalHotkeyManager.signature else {
                    return OSStatus(eventNotHandledErr)
                }

                let manager = Unmanaged<GlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                let actionID = hotKeyID.id
                Task { @MainActor in
                    manager.handleCarbonHotKey(id: actionID)
                }
                return noErr
            },
            1,
            &eventSpec,
            userData,
            &eventHandlerRef
        )
    }

    private func handleCarbonHotKey(id: UInt32) {
        guard let action = HotkeyAction.allCases.first(where: { $0.carbonHotKeyID == id }) else {
            return
        }
        onActionTriggered?(action)
    }

    private func persistBindings() {
        let rawDict = Dictionary(uniqueKeysWithValues: bindings.map { ($0.key.rawValue, $0.value) })
        if let data = try? JSONEncoder().encode(rawDict) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    private static func loadBindings(from defaults: UserDefaults) -> [HotkeyAction: KeyCombo] {
        guard let data = defaults.data(forKey: storageKey),
              let rawDict = try? JSONDecoder().decode([String: KeyCombo].self, from: data) else {
            return HotkeyAction.defaultBindings
        }

        var loaded: [HotkeyAction: KeyCombo] = [:]
        for (key, value) in rawDict {
            if let action = HotkeyAction(rawValue: key) {
                loaded[action] = value
            }
        }
        return loaded
    }
}
