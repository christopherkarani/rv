import Foundation
import RVDomain
import RVIsolation
import Testing
@testable import RVCLI

/// L3: every way `rv box` can fail to start is one line why and one fix.
@Suite("rv box start failures read as one line and one fix")
struct BoxStartFailureTests {
    /// The workspace host's own words for each start failure, as
    /// `WorkspaceCommandRun` writes them on macOS (copied here so the
    /// mapping is checked on every platform; `BoxStartFailureMacTests`
    /// walks the real enums on the Mac).
    static let hostMessages = [
        "the workspace host was refused: the installed workspace host is not pinned to this build; any host this start launched was stopped; run 'rv doctor', and 'rv workspace leftovers' for anything it left",
        "the workspace host did not answer within 15 s; any host this start launched was stopped; run 'rv doctor', and 'rv workspace leftovers' for anything it left",
        "workspace host did not become ready in time; the host this start launched was stopped; run 'rv doctor', and 'rv workspace leftovers' for anything it left",
        "workspace host did not become ready in time; run 'rv workspace status' to check it, or 'rv doctor' if it persists",
        "the workspace host this start launched is still mounting or recovering; it keeps running in the background — run 'rv workspace status' to see when it is ready, then 'rv workspace start' again to attach",
        "the workspace host is still mounting or recovering",
        "workspace path is unusable",
        "home directory cannot be a workspace root; pass --workspace <project directory>",
        "workspace host executable is missing",
        "workspace host failed to start",
        "workspace host endpoint is unavailable",
        "workspace host did not become ready",
        "workspace host did not become ready and was stopped",
        "workspace host failed",
        "workspace host is not reachable; run 'rv workspace status' to check its state, or 'rv doctor' if it stays unreachable",
        "stale endpoint: the saved endpoint could not be used; this check did not change the volume or saved tree — run 'rv workspace status' to re-check, or 'rv doctor' if it persists",
        "recovery blocked: publicationConflict: run 'rv workspace status' for state, or 'rv workspace abandon' to restore the saved tree and keep the volume as a detached disk image",
        "recovery blocked: missingVolume: the volume is already absent (for example after a logout or reboot) and the saved tree is untouched; its disk image can still hold unpublished work: run 'rv workspace abandon' to restore the saved tree and keep that image (it prints the image path and the hdiutil command to copy files out), or 'rv workspace status' for state",
        "recovery blocked: tornLog: abandon will refuse; run 'rv workspace status' and 'rv doctor' for state",
        "workspace recovery is required: run 'rv workspace status' for state; run 'rv workspace abandon' only when that status is publicationConflict or missingVolume",
        "runtime resource profile 'claude-app' is unavailable for this project",
        "runtime resource profile 'claude-app' staging failed: ~/.claude.json is unusable",
        "runtime resource profile is unavailable",
        "runtime resource staging failed: ~/.claude.json is unusable",
        "runtime resource profile 'box-opencode-5' staging failed: secret RV_CODEX_ACCESS_TOKEN: provider failed: rv will not send that refresh token again; store a new refresh token in keychain item rv.secrets / RV_CODEX_REFRESH_TOKEN, or if the issuer does not rotate refresh tokens run `rv secrets oauth-reset <secret>` (reauthorize) is unusable",
        "incompatible workspace protocol; close the workspace and retry (rv workspace close)",
        "unauthorized workspace client",
        "workspace is closing",
        "workspace is closed",
        "workspace runtime limit reached",
        "workspace host client queue is overloaded",
        "workspace host timed out",
        "workspace host disconnected",
        "workspace host rejected the request",
        "invalid workspace request",
        "command exceeds the workspace control limit (256 arguments, 4096 bytes each, 65536 bytes total)",
        "operator permits not yet available",
        "runtime teardown failed",
        "runtime not found",
        "runtime has no terminal",
        "terminal input is owned by another client",
        "terminal subscriber limit reached",
        "terminal input was partially written",
        "terminal client fell behind",
        "terminal output closed",
        "terminal size is out of range",
        "contained workspace host is unavailable on this platform; run 'rv doctor' to check the installation",
        ContainedRuntimeRefusal.message,
        WorkspaceCommandRun.hostNotReachableText,
    ]

    /// Each known message has its own entry (never the fallback), and
    /// every refusal is exactly two lines: `✕` or `◐` why, `>` fix.
    @Test(arguments: hostMessages)
    func eachKnownFailureIsOneLineAndOneFix(_ message: String) {
        let refusal = BoxStartFailure.refusal(message)
        #expect(BoxStartFailure.entries.contains { message.hasPrefix($0.prefix) }, "no entry for: \(message)")
        Self.expectOneLineOneFix(refusal)
    }

    /// The plain words the v4 frame asks for: no host jargon on the why.
    @Test(arguments: hostMessages)
    func noInternalWordsReachTheWhy(_ message: String) {
        let why = BoxStartFailure.refusal(message).why.lowercased()
        for word in ["endpoint", "peer-trust", "publicationconflict", "missingvolume", "runtime", "workspace host", "uuid"] {
            #expect(why.contains(word) == false, "\(word) in: \(why)")
        }
    }

    @Test func thePeerTrustRefusalIsTheV4Frame() {
        let refusal = BoxStartFailure.refusal(Self.hostMessages[0])
        #expect(refusal.text == """
            ✕ Boxes can't open on this Mac: the box helper's trust pin doesn't match this rv.
              > see the fix (it needs an administrator): rv doctor

            """)
    }

    @Test func aStillStartingBoxIsASetupStepNotAStop() {
        let refusal = BoxStartFailure.refusal(Self.hostMessages[4])
        #expect(refusal.text == """
            ◐ The box is still starting in the background.
              > run rv box again once it is ready: rv box list

            """)
    }

    /// A message no entry knows: a generic line and rv doctor, never the
    /// host's own text or the commands (with paths) it quotes.
    /// A start that failed on one key names that key's fix, never the
    /// profile, and never sends anyone to `rv init` (2026-12-20: a blocked
    /// ChatGPT sign-in read as "the profile doesn't serve this project").
    @Test func aKeyThatFailedNamesItsOwnFix() {
        let blocked = BoxStartFailure.refusal(
            "runtime resource profile 'box-opencode-5' staging failed: secret RV_CODEX_ACCESS_TOKEN: provider failed: "
                + "rv will not send that refresh token again (reauthorize) is unusable")
        #expect(blocked.fix == "sign in once more: rv auth codex login")
        #expect(blocked.why.contains("ChatGPT"))
        let offline = BoxStartFailure.refusal(
            "runtime resource staging failed: secret RV_CODEX_ACCESS_TOKEN: provider unavailable: offline; "
                + "rv tries again on the next request (retry) is unusable")
        #expect(offline.fix == "check your connection, then run rv box again")
        #expect(BoxStartFailure.said(offline, again: "rv opencode", agentStarted: false, agent: nil).fix
            == "check your connection, then run rv opencode again")
        let other = BoxStartFailure.refusal(
            "runtime resource profile 'p' staging failed: secret GEMINI_API_KEY: not found: gone is unusable")
        #expect(other.why.contains("GEMINI_API_KEY"))
        #expect(other.fix == "see your keys: rv keys")
        for message in Self.hostMessages + ["runtime resource profile 'p' staging failed: secret : x is unusable"] {
            let refusal = BoxStartFailure.refusal(message)
            #expect((refusal.fix ?? "").contains("rv init") == false, "\(message)")
            Self.expectOneLineOneFix(refusal)
        }
    }

    /// A start the host refused closes the box it opened unless an agent
    /// runs there (2026-12-20: a refused rv opencode left rykan-website's
    /// box up with nobody in it). Stopped or unanswered starts always close.
    @Test func aRefusedStartClosesTheBoxItOpenedWhenNobodyWorksThere() {
        let close = WorkspaceCommandRun.closesAfterFailedLaunch
        #expect(close(false, false, { false }))
        #expect(close(false, false, { true }) == false)
        #expect(close(true, false, { true }))
        #expect(close(false, true, { true }))
    }

    @Test func anUnknownMessageNeverEchoesTheHost() {
        let generic = "✕ The box could not start.\n  > rv doctor\n"
        for message in ["the moon is in the way; run 'rv workspace abandon --workspace /Users/chris/secret'",
                        "weird — nothing else", "", "line one\nline two; 'rv x\ny'"] {
            let refusal = BoxStartFailure.refusal(message)
            #expect(refusal.text == generic)
            Self.expectOneLineOneFix(refusal)
        }
    }

    /// `--verbose`: the host's words, on one line of their own.
    @Test func verboseDetailIsOneSanitizedLine() {
        #expect(BoxStartFailure.detail("a\nb; 'rv x'\n") == "  host said: a b; 'rv x'\n")
        #expect(BoxStartFailure.detail("bell\u{07}").contains("\u{07}") == false)
    }

    /// With a trust reason in hand, an unreachable or refused helper is the
    /// trust pin; without one it stays what the host said.
    @Test func aTrustReasonTurnsUnreachableIntoTheTrustPin() {
        let reason = "the peer-trust manifest at /Library/rv/peer-trust.json grants no workspaceHost role"
        for message in [WorkspaceCommandRun.hostNotReachableText, "unauthorized workspace client",
                        Self.hostMessages[0]] {
            #expect(BoxStartFailure.mayBeTrust(message))
            #expect(BoxStartFailure.refusal(message, hostTrustReason: reason) == BoxStartFailure.trustPin)
        }
        #expect(BoxStartFailure.refusal(WorkspaceCommandRun.hostNotReachableText, hostTrustReason: nil).why
            == "The box helper started but rv can't reach it.")
        // Other failures do not become the trust pin.
        #expect(BoxStartFailure.refusal("workspace host timed out", hostTrustReason: reason).why
            == "The box helper did not answer in time.")
    }

    /// A box helper from before the last rv update still holds the folder:
    /// the refusal names it and how to stop it, not the trust pin, and it
    /// wins over a trust reason too. Without a stale pid nothing changes.
    @Test func aStaleHelperIsNamedInsteadOfTheTrustPin() {
        let reason = "the peer-trust manifest at /Library/rv/peer-trust.json grants no workspaceHost role"
        let expected = BoxStartFailure.staleHost(pid: 4242)
        #expect(expected.text == """
            ✕ A box helper from before your last rv update is still running for this folder.
              > stop it, then try again: kill 4242

            """)
        Self.expectOneLineOneFix(expected)
        for message in [WorkspaceCommandRun.hostNotReachableText, "unauthorized workspace client",
                        Self.hostMessages[0]] {
            #expect(BoxStartFailure.refusal(message, staleHostPID: 4242) == expected)
            #expect(BoxStartFailure.refusal(message, hostTrustReason: reason, staleHostPID: 4242) == expected)
        }
        #expect(BoxStartFailure.refusal(Self.hostMessages[0], staleHostPID: nil) == BoxStartFailure.trustPin)
        #expect(BoxStartFailure.refusal("unauthorized workspace client") == BoxStartFailure.trustPin)
        // A failure a stale helper can't cause keeps its own line.
        #expect(BoxStartFailure.refusal("workspace host timed out", staleHostPID: 4242).why
            == "The box helper did not answer in time.")
    }

    /// Every recovery-blocked reason has a plain line and no internal name.
    @Test(arguments: ["publicationConflict", "missingVolume", "ambiguousOwnership", "ambiguousSavedTree",
                      "unprovenProcess", "unrelatedMount", "tornLog", "corrupt"])
    func everyRecoveryBlockedReasonReadsPlainly(_ reason: String) {
        let refusal = BoxStartFailure.refusal("recovery blocked: \(reason): abandon will refuse; run 'rv doctor'")
        #expect(refusal != BoxStartFailure.fallback)
        #expect(refusal.why.contains(reason) == false)
        Self.expectOneLineOneFix(refusal)
    }

    /// `BoxPlan.hostRefusal` is the same catalog, so L1's callers changed
    /// nothing.
    @Test func hostRefusalUsesTheCatalog() {
        for message in Self.hostMessages {
            #expect(BoxPlan.hostRefusal(message) == BoxStartFailure.refusal(message))
        }
    }

    /// Build 19 (20 Dec): a second `rv claude` on a Mac busy with a build
    /// missed its handshake, and the screen said the helper "did not
    /// understand this start → rv doctor". It is a start to try again.
    @Test func aBoxThatMissedItsHandshakeIsStartedAgainNotDoctored() {
        // What the host sends (`workspaceControlDetail`), and what an older one did.
        #expect(BoxStartFailure.neverCheckedIn(
            "invalid workspace request: apply(RVIsolation.IsolationApplyError.seatbeltNotEstablished)"))
        let message = "invalid workspace request: apply(seatbeltNotEstablished)"
        let refusal = BoxStartFailure.refusal(message)
        #expect(refusal == BoxStartFailure.notReadyInTime)
        Self.expectOneLineOneFix(refusal)
        let said = BoxStartFailure.said(refusal, again: "rv claude", agentStarted: false, agent: "Claude")
        #expect(said.fix == "start it again: rv claude")
        #expect(said.text.contains("rv doctor") == false)
        // Any other apply failure is still the helper's.
        #expect(BoxStartFailure.refusal("invalid workspace request: apply(RVIsolation.IsolationApplyError.backendMismatch)")
            .why == "The box helper did not understand this start.")
    }

    /// 21 Dec: the Swift box booted and stopped 6 s later, and the screen
    /// guessed "your Mac was busy". With the box's own note, rv says the
    /// box stopped and shows the box's words; a holder that never answered
    /// is still a start to try again.
    @Test func aBoxThatStoppedWhileStartingSaysWhatTheBoxSaid() {
        let stopped = BoxStartFailure.stoppedWhileStarting("cannot mount /opt/rv/swift: invalid argument")
        Self.expectOneLineOneFix(stopped.refusal)
        #expect(stopped.refusal.why == "The box stopped while it was starting.")
        #expect(stopped.detail == "  box said: cannot mount /opt/rv/swift: invalid argument\n")
        let said = BoxStartFailure.said(stopped.refusal, again: "rv claude", agentStarted: false, agent: "Claude")
        #expect(said.fix == "start it again: rv claude")
        let slow = BoxStartFailure.stoppedWhileStarting("the box holder for /p did not answer on /tmp/rvbox-501/x.sock")
        #expect(slow.refusal == BoxStartFailure.notReadyInTime && slow.detail.isEmpty)
        #expect(BoxStartFailure.notReadyInTime.why.contains("busy") == false)
    }

    /// 22 Dec 2026: `rv opencode` said only "The box helper quit while the
    /// box was starting." Its own last words now follow on a line.
    @Test func aHelperThatQuitSaysWhy() {
        let message = "workspace host failed: workspace host failed: apply(cancelled)"
        #if os(macOS)
        #expect(WorkspaceCommandRun.text(WorkspaceHostFailure.hostExited(1, said: "workspace host failed: apply(cancelled)")) == message)
        #expect(WorkspaceCommandRun.text(WorkspaceHostFailure.hostExited(1)) == "workspace host failed")
        #endif
        #expect(BoxStartFailure.refusal(message).why == "The box helper quit while the box was starting.")
        #expect(BoxStartFailure.helperSaid(message) == "  box helper said: workspace host failed: apply(cancelled)\n")
        #expect(BoxStartFailure.helperSaid("workspace host failed") == nil)
        #expect(BoxStartFailure.helperSaid("workspace host failed to start") == nil)
        let refused = "invalid workspace request: apply(runtimeLaunchFailed)"
        #expect(BoxStartFailure.refusal(refused).why == "The box helper did not understand this start.")
        #expect(BoxStartFailure.helperSaid(refused) == "  box helper said: apply(runtimeLaunchFailed)\n")
        #expect(BoxStartFailure.helperSaid("invalid workspace request") == nil)
    }

    /// 24 Dec 2026, ~/rv_test: a box rv lost track of sent Chris to
    /// `rv workspace status`, which pointed back at itself. Box words name
    /// box commands, and this one names the one that settles it.
    @Test func aBoxRvLostTrackOfNamesTheBoxCommandThatSettlesIt() {
        let refusal = BoxStartFailure.refusal(
            "recovery blocked: ambiguousOwnership: the workspace's owner lock is gone or was rewritten")
        #expect(refusal.fix == "put your files back and keep the box's copy as a disk image: rv box close")
        for entry in BoxStartFailure.entries {
            #expect(entry.refusal.fix?.contains("rv workspace") != true, "\(entry.prefix)")
        }
    }

    /// 24 Dec 2026, ~/CodingProjects/rv: an rv opencode start the host
    /// stopped before the agent ran said "did not understand this start"
    /// and sent Chris to rv doctor; a fresh start was all it needed.
    @Test func aStartWhoseProcessesTheHostCouldNotOwnSaysStartAgain() {
        for message in [
            "invalid workspace request: apply(the process group could not be owned)",
            "invalid workspace request: apply(RVIsolation.IsolationApplyError.lifetimeBoundaryFailed)",
        ] {
            let refusal = BoxStartFailure.refusal(message)
            #expect(refusal.why == "The box helper couldn't take charge of the agent's processes, so rv stopped this start before the agent ran.")
            #expect(refusal.fix == "run rv box again; if it repeats: rv doctor")
            #expect(BoxStartFailure.code(message) != "other")
        }
        #expect(BoxStartFailure.refusal("invalid workspace request: apply(runtimeLaunchFailed)").why
            == "The box helper did not understand this start.")
    }

    /// 22 Dec 2026, Pantaa_Website: a Claude whose window was gone kept the
    /// box busy, and each new start gave up as "did not understand".
    @Test func aStartThatCouldNotJoinSaysWhoHoldsTheBox() {
        let cancelled = "invalid workspace request: apply(RVIsolation.IsolationApplyError.cancelled)"
        #expect(BoxStartFailure.couldNotJoin(cancelled))
        #expect(BoxStartFailure.couldNotJoin("invalid workspace request: apply(RVIsolation.IsolationApplyError.seatbeltNotEstablished)"))
        #expect(BoxStartFailure.couldNotJoin("workspace host disconnected") == false)
        let gone = BoxStartFailure.busyBox(windowless: ["claude"], elsewhere: [("pi", "ttys004")])
        #expect(gone?.why == "This folder's box still runs claude from a window that's gone, so this start couldn't get in.")
        #expect(gone?.fix == "end it, its work lands: rv box done")
        let busy = BoxStartFailure.busyBox(windowless: [], elsewhere: [("claude", "ttys004"), ("claude", nil)])
        #expect(busy?.why == "This folder's box is busy with claude in ttys004, so this start couldn't get in.")
        #expect(BoxStartFailure.busyBox(windowless: [], elsewhere: []) == nil)
    }

    @Test func aStartFailureNoteKeepsItsLastLinesAndOnlyThisStartsOne() throws {
        #expect(BoxStartFailureNote.text([]) == nil)
        #expect(BoxStartFailureNote.text(["a", " ", "b\u{1b}[31m", "c", "d"]) == "b[31m · c · d")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let before = Date()
        BoxStartFailureNote.write(["vm stopped: boot failed"], directory: directory)
        #expect(BoxStartFailureNote.read(directory: directory, since: before) == "vm stopped: boot failed")
        #expect(BoxStartFailureNote.read(directory: directory, since: before.addingTimeInterval(60)) == nil)
        BoxStartFailureNote.remove(directory: directory)
        #expect(BoxStartFailureNote.read(directory: directory, since: before) == nil)
    }

    /// Every refusal the box front door itself can give, too.
    @Test func everyBoxRefusalIsOneLineAndOneFix() {
        var refusals: [BoxRefusal] = [
            BoxPlan.missingFolder, BoxPlan.noHome, BoxPlan.linuxHostRefusal, BoxPlan.shellNeedsTerminal,
        ]
        refusals += BoxStartFailure.entries.map(\.refusal)
        for refusal in refusals { Self.expectOneLineOneFix(refusal) }
    }

    static func expectOneLineOneFix(_ refusal: BoxRefusal, sourceLocation: SourceLocation = #_sourceLocation) {
        let lines = refusal.text.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == 3 && lines[2].isEmpty, "\(refusal.text)", sourceLocation: sourceLocation)
        #expect(lines.first.map { $0.hasPrefix("✕ ") || $0.hasPrefix("◐ ") } == true, sourceLocation: sourceLocation)
        #expect(lines.dropFirst().first?.hasPrefix("  > ") == true, sourceLocation: sourceLocation)
        #expect(refusal.why.contains(";") == false, "two ideas: \(refusal.why)", sourceLocation: sourceLocation)
        let fix = refusal.fix ?? ""
        let command = fix.components(separatedBy: ": ").last ?? fix
        #expect(command.hasPrefix("rv ") || command.hasPrefix("cd ") || command.hasPrefix("reinstall rv")
                    || command.hasPrefix("guard agents") || command.hasPrefix("kill "),"fix must end in a command: \(fix)",
                sourceLocation: sourceLocation)
    }
}
