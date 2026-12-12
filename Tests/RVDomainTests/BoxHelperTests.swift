import RVDomain
import Testing

/// A running box helper from an older rv is stale on any definite reason,
/// current only when every check answered, and unknown otherwise; only a
/// stale helper with nothing attached is stopped in a batch.
@Suite("Box helper staleness")
struct BoxHelperTests {
    static func facts(
        replaced: Bool? = false, invalid: Bool? = false, other: Bool? = false, attached: Bool? = false
    ) -> BoxHelperFacts {
        BoxHelperFacts(
            pid: 30590, startSeconds: 100, workspace: "/Users/me/rv_test",
            replacedSinceLaunch: replaced, signatureInvalid: invalid, otherInstall: other, attached: attached)
    }

    @Test func everyCheckAnsweredNoIsCurrent() {
        #expect(Self.facts().verdict == .current)
        #expect(Self.facts().isBatchStoppable == false)
    }

    @Test func anyDefiniteReasonIsStale() {
        #expect(Self.facts(replaced: true).verdict == .stale([.replaced]))
        #expect(Self.facts(invalid: true).verdict == .stale([.signatureInvalid]))
        // The 2026-12-11 helper: replaced on disk and refused by code signing.
        #expect(Self.facts(replaced: true, invalid: true, other: nil).verdict == .stale([.replaced, .signatureInvalid]))
    }

    @Test func aCheckThatCouldNotAnswerIsNeverHealthy() {
        #expect(Self.facts(replaced: nil).verdict == .unknown)
        #expect(Self.facts(invalid: nil).verdict == .unknown)
        #expect(Self.facts(replaced: nil, invalid: nil, other: nil).isBatchStoppable == false)
    }

    /// A doctor run from a dev build sees the installed helper as another
    /// install; that alone must not call a healthy helper older (Mac test,
    /// PR 740: it offered `kill` for a live Claude box).
    @Test func anotherInstallAloneIsNotStale() {
        #expect(Self.facts(other: true).verdict == .current)
        #expect(Self.facts(other: nil).verdict == .current)
        #expect(Self.facts(other: true, attached: false).isBatchStoppable == false)
        #expect(Self.facts(replaced: true, other: true).verdict == .stale([.replaced]))
    }

    @Test func onlyAStaleHelperWithNothingAttachedIsStoppedInABatch() {
        #expect(Self.facts(replaced: true, attached: false).isBatchStoppable)
        #expect(Self.facts(replaced: true, attached: true).isBatchStoppable == false)
        #expect(Self.facts(replaced: true, attached: nil).isBatchStoppable == false)
    }

    @Test func aReusedPidIsAnotherProcess() {
        let first = Self.facts()
        var reused = first
        reused.startSeconds = 200
        #expect(first.isSameProcess(as: first))
        #expect(first.isSameProcess(as: reused) == false)
    }

    @Test func theScanListsOnlyStaleHelpers() {
        let scan = BoxHelperScan.scanned([Self.facts(), Self.facts(invalid: true), Self.facts(other: nil)], unreadable: 0)
        #expect(scan.stale.map(\.verdict) == [.stale([.signatureInvalid])])
        #expect(BoxHelperScan.unavailable.stale.isEmpty)
    }
}
