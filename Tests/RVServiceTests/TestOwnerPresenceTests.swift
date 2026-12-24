import Foundation
import RVIPC
import Testing
@testable import RVService

/// docs/security/test-owner-presence.md. The first test runs in every build;
/// the rest only in a debug build made with RV_TEST_OWNER_PRESENCE=1.
struct TestOwnerPresenceTests {
    /// The variable alone changes nothing: a build without the feature
    /// checks the login password whatever rvd's environment says.
    @Test func theVariableAloneLeavesTheLoginPasswordCheckInANormalBuild() {
        let checker = OwnerPresence.liveChecker(environment: ["RV_TEST_OWNER_PASSWORD": "hunter2"])
        #if RV_TEST_OWNER_PRESENCE && !canImport(LocalAuthentication)
        #expect(checker is TestOwnerPasswordChecker)
        #else
        #expect(checker is UnixChkpwdChecker)
        #endif
    }

    @Test func noVariableOrAnEmptyOneIsTheLoginPasswordCheckInEveryBuild() {
        #expect(OwnerPresence.liveChecker(environment: [:]) is UnixChkpwdChecker)
        #expect(OwnerPresence.liveChecker(environment: ["RV_TEST_OWNER_PASSWORD": ""]) is UnixChkpwdChecker)
    }

    #if RV_TEST_OWNER_PRESENCE
    @Test func theTestCheckerAcceptsOnlyTheHarnessPassword() async {
        let checker = TestOwnerPasswordChecker(expected: "correct horse")
        #expect(await checker.check("correct horse") == true)
        #expect(await checker.check("correct hors") == false)
        #expect(await checker.check("correct horse ") == false)
        #expect(await checker.check("Correct horse") == false)
        #expect(await checker.check("") == false)
        #expect(await checker.check("correct\0horse") == false)
        #expect(await checker.check(String(repeating: "a", count: 512)) == false)
    }
    #endif
}
