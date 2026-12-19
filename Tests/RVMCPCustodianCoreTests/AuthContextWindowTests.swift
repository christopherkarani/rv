import Foundation
import LocalAuthentication
import Synchronization
import Testing
@testable import RVMCPCustodianCore

@Suite("Approval keychain auth window")
struct AuthContextWindowTests {
    final class Clock: Sendable {
        private let start = ContinuousClock.now
        private let offset = Mutex(Duration.zero)
        var now: ContinuousClock.Instant { start + offset.withLock { $0 } }
        func advance(_ by: Duration) { offset.withLock { $0 += by } }
    }

    @Test func contextIsReusedInsideTheWindow() {
        let clock = Clock()
        let window = AuthContextWindow(duration: .seconds(30), now: { clock.now })
        let first = window.current()
        clock.advance(.seconds(29))
        #expect(window.current() === first)
    }

    @Test func contextExpiresAtTheDeadlineAndTheOldOneIsInvalidated() {
        let clock = Clock()
        let window = AuthContextWindow(duration: .seconds(30), now: { clock.now })
        let first = window.current()
        window.authenticated()
        clock.advance(.seconds(30))
        let second = window.current()
        #expect(second !== first)
        // A burst keeps reusing the replacement until its own deadline.
        window.authenticated()
        clock.advance(.seconds(10))
        #expect(window.current() === second)
        clock.advance(.seconds(20))
        #expect(window.current() !== second)
    }

    @Test func idleTimeBeforeFirstUseDoesNotShortenTheWindow() {
        let clock = Clock()
        let window = AuthContextWindow(duration: .seconds(30), now: { clock.now })
        clock.advance(.seconds(600))
        let first = window.current()
        clock.advance(.seconds(29))
        #expect(window.current() === first)
    }

    @Test func aSheetLeftOpenPastTheWindowStillCoversTheNextRead() {
        // 19 Dec: a sheet up for 47 s was answered, then the next key read
        // asked again because the window had counted from when it opened.
        let clock = Clock()
        let window = AuthContextWindow(duration: .seconds(30), now: { clock.now })
        let first = window.current()
        clock.advance(.seconds(47))
        window.authenticated()
        clock.advance(.milliseconds(200))
        #expect(window.current() === first)
        clock.advance(.seconds(30))
        #expect(window.current() !== first)
    }

    @Test func aRepeatedAuthenticationDoesNotExtendTheWindow() {
        let clock = Clock()
        let window = AuthContextWindow(duration: .seconds(30), now: { clock.now })
        let first = window.current()
        window.authenticated()
        clock.advance(.seconds(20))
        window.authenticated()
        clock.advance(.seconds(10))
        #expect(window.current() !== first)
    }

    @Test func aContextNobodyAnsweredIsStillReplacedInTime() {
        let clock = Clock()
        let window = AuthContextWindow(duration: .seconds(30), now: { clock.now })
        let first = window.current()
        clock.advance(.seconds(299))
        #expect(window.current() === first)
        clock.advance(.seconds(1))
        #expect(window.current() !== first)
    }

    @Test func resetEndsTheWindowEarly() {
        let clock = Clock()
        let window = AuthContextWindow(duration: .seconds(30), now: { clock.now })
        let first = window.current()
        window.reset()
        #expect(window.current() !== first)
    }

    @Test func aRecentMacUnlockNeverStandsInForTheSheet() {
        // A Touch ID unlock of the Mac must not satisfy a key read an agent
        // timed right after it; bursts reuse the evaluated context instead.
        let window = AuthContextWindow(duration: .seconds(30))
        #expect(window.current().touchIDAuthenticationAllowableReuseDuration == 0)
    }

    /// The sheet finishes "RVApprovals is trying to …" with rv's words for
    /// the one key use they were given for, and its own words otherwise.
    @Test func theSheetSaysTheCommandsWordsOnlyForItsOwnKeyUse() {
        let clock = Clock()
        let window = AuthContextWindow(duration: .seconds(30), now: { clock.now })
        #expect(window.current().localizedReason == AuthContextWindow.defaultReason)
        window.reset(reason: "trust your MCP servers")
        #expect(window.current().localizedReason == "trust your MCP servers")
        window.authenticated()
        clock.advance(.seconds(30))
        #expect(window.current().localizedReason == AuthContextWindow.defaultReason)
        window.reset()
        #expect(window.current().localizedReason == AuthContextWindow.defaultReason)
    }
}
