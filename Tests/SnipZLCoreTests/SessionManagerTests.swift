import SnipZLCore
import Testing

@Suite("SessionManager Tests")
@MainActor
struct SessionManagerTests {
    @Test("Enforces single active session and invokes teardown once on exit")
    func enforcesSingleSessionAndTeardown() {
        let manager = SessionManager()
        var teardownCount = 0

        #expect(manager.state == .idle)
        #expect(manager.begin(.capturing) { teardownCount += 1 })
        #expect(manager.state == .capturing)

        // Cannot jump straight from capturing to recording without ending capture first
        #expect(!manager.begin(.recordSelecting))
        #expect(manager.state == .capturing)

        // Substate transition capturing -> scrollingCapture is permitted
        #expect(manager.transition(to: .scrollingCapture))
        #expect(manager.state == .scrollingCapture)

        // Ending session executes teardown once and resets to idle
        manager.endCurrentSession()
        #expect(manager.state == .idle)
        #expect(teardownCount == 1)
        #expect(manager.completedSessionCount == 1)

        // Calling endCurrentSession again is a safe no-op
        manager.endCurrentSession()
        #expect(teardownCount == 1)
    }

    @Test("Supports full recording lifecycle transitions")
    func recordingLifecycleTransitions() {
        let manager = SessionManager()
        var cleaned = false

        #expect(manager.begin(.recordSelecting) { cleaned = true })
        #expect(manager.transition(to: .recording))
        #expect(manager.transition(to: .recordingPaused))
        #expect(manager.transition(to: .recording))
        #expect(manager.transition(to: .videoTrimming))

        manager.endCurrentSession()
        #expect(manager.state == .idle)
        #expect(cleaned)
    }
}
