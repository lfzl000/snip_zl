import Foundation

/// Enforces the single-active-session invariant and guarantees explicit resource teardown on return to `.idle`.
@MainActor
public final class SessionManager: ObservableObject {
    @Published public private(set) var state: AppSessionState = .idle
    @Published public private(set) var completedSessionCount: Int = 0

    private var activeTeardown: (() -> Void)?

    public init() {}

    /// Attempts to enter a new ephemeral session state.
    /// - Returns: `true` if transition succeeded, `false` if blocked by an incompatible active session.
    @discardableResult
    public func begin(_ targetState: AppSessionState, teardown: (() -> Void)? = nil) -> Bool {
        guard targetState != .idle else {
            endCurrentSession()
            return true
        }

        guard canTransition(from: state, to: targetState) else {
            return false
        }

        if state != .idle, !isSubstateTransition(from: state, to: targetState) {
            let previousTeardown = activeTeardown
            activeTeardown = nil
            previousTeardown?()
        }

        state = targetState
        if let teardown {
            activeTeardown = teardown
        }
        return true
    }

    /// Transitions within an active multi-step workflow (e.g., `recordSelecting` -> `recording` -> `videoTrimming`)
    /// while preserving or updating the teardown closure.
    @discardableResult
    public func transition(to nextState: AppSessionState, updatingTeardown newTeardown: (() -> Void)? = nil) -> Bool {
        guard canTransition(from: state, to: nextState) else {
            return false
        }
        state = nextState
        if let newTeardown {
            activeTeardown = newTeardown
        }
        if nextState == .idle {
            endCurrentSession()
        }
        return true
    }

    /// Terminates the active session, executes its teardown hook inside an autoreleasepool, and resets to `.idle`.
    public func endCurrentSession() {
        let teardown = activeTeardown
        activeTeardown = nil

        let wasActive = state != .idle
        state = .idle

        autoreleasepool {
            teardown?()
        }

        if wasActive {
            completedSessionCount += 1
        }
    }

    private func isSubstateTransition(from current: AppSessionState, to next: AppSessionState) -> Bool {
        switch (current, next) {
        case (.capturing, .scrollingCapture),
             (.scrollingCapture, .capturing),
             (.recordSelecting, .recording),
             (.recording, .recordingPaused),
             (.recordingPaused, .recording),
             (.recording, .videoTrimming),
             (.recordingPaused, .videoTrimming):
            return true
        default:
            return false
        }
    }

    private func canTransition(from current: AppSessionState, to next: AppSessionState) -> Bool {
        if next == .idle { return true }
        if current == .idle { return true }
        if current == .settingsOpen { return true }
        if isSubstateTransition(from: current, to: next) { return true }
        return false
    }
}
