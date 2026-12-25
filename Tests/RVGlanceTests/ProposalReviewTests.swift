import Foundation
import Synchronization
import Testing
import RVDomain
import RVIPC
@testable import RVGlance

/// The F2 seam on the menu bar's side: the proposal sheet shows rvd's
/// projection of its stored row, Touch ID starts only from a tap on that
/// sheet with rvd's own reason, Deny answers without a prompt, and an
/// expired proposal is never approvable.
struct ProposalReviewTests {
    static let id = ProposalID(number: 3)
    static let now = Date(timeIntervalSince1970: 1_700_000_000)
    static let fingerprint = "a7c8351f02b9"
    static let prompt = "approve rv proposal p-3, check words x · y · z: 2 packs are turned off: a, b [a7c8351f02b9]"

    static func item(
        status: UIProposalStatus = .awaitingAuthentication, prompt: String? = prompt, from: String? = "claude",
        tooLong: Bool = false, answeredBefore: Bool = false
    ) -> UIProposalItemDTO {
        UIProposalItemDTO(
            id: id, fingerprint: fingerprint, from: from, cwd: "/Users/chris/rv",
            looser: "2 packs are turned off: core.git, core.filesystem", packs: ["core.git", "core.filesystem"],
            agentSays: "trust me", promptText: prompt, status: status, createdWall: now,
            expiresWall: now.addingTimeInterval(6 * 86_400 + 100), tooLongToApprove: tooLong,
            answeredBefore: answeredBefore)
    }

    static func bundle(_ item: UIProposalItemDTO = item(), challenge: UUID? = UUID()) -> UIProposalChallengeBundleDTO {
        UIProposalChallengeBundleDTO(
            challenge: challenge.map {
                UIProposalChallengeDTO(
                    challengeID: $0, id: item.id, uiConnectionID: UUID(), issuedWall: now, advisoryLifetimeSeconds: 300)
            },
            item: item)
    }

    static func reviewing(_ bundle: UIProposalChallengeBundleDTO) -> ProposalReview {
        var review = ProposalReview()
        _ = review.reduce(.openTapped(id: bundle.item.id))
        _ = review.reduce(.bindReplied(id: bundle.item.id, .success(bundle)))
        return review
    }

    // MARK: The sheet

    @Test func theSheetShowsWhatGetsLooserEveryPackAndTheTerminalsWords() throws {
        let sheet = ProposalSheet(Self.item(), challengeID: UUID(), now: Self.now)
        #expect(sheet.title == "Needs you")
        #expect(sheet.subtitle == "claude is waiting · loosen · expires in 6d")
        #expect(sheet.looser == "Looser: 2 packs are turned off: core.git, core.filesystem")
        #expect(sheet.packs == ["core.git", "core.filesystem"])
        #expect(sheet.who == "from claude · /Users/chris/rv")
        let words = try #require(CheckWords.line(forFingerprint: Self.fingerprint))
        #expect(sheet.checkWords == "Check the words in your terminal: \(words)")
        #expect(sheet.idLine == "proposal p-3 · fingerprint a7c8351f02b9 · rv proposals p-3")
        #expect(sheet.canApprove && sheet.canReject)
        #expect(ProposalSheet.approveLabel == "Allow with Touch ID")
        #expect(ProposalSheet.touchIDReason(Self.item()) == Self.prompt)
    }

    @Test func anExpiredOrDecidedOrLockedProposalCannotBeApproved() {
        let expired = ProposalSheet(Self.item(status: .expired, prompt: nil), now: Self.now)
        #expect(expired.canApprove == false && expired.canReject == false)
        #expect(expired.unavailable == "This proposal expired. Nothing changed.")
        #expect(expired.subtitle == "claude is waiting · loosen · expired")
        #expect(ProposalSheet(Self.item(status: .rejected, prompt: nil), now: Self.now).canApprove == false)
        #expect(ProposalSheet(Self.item(status: .lockedOut, prompt: nil), challengeID: UUID(), now: Self.now)
            .unavailable == UnlockSheet.lockedOutLine)
        // No prompt from rvd, or no challenge: nothing may approve.
        #expect(ProposalSheet(Self.item(prompt: nil), challengeID: UUID(), now: Self.now).canApprove == false)
        #expect(ProposalSheet(Self.item(), now: Self.now).canApprove == false)
    }

    @Test func outcomesUseTheCLIsWords() {
        let looser = "2 packs are turned off: a, b"
        #expect(ProposalOutcomeText.line(UIProposalStatusDTO(id: Self.id, status: .approved), looser: looser)
            == "✓ Approved p-3: 2 packs are turned off: a, b")
        #expect(ProposalOutcomeText.line(UIProposalStatusDTO(id: Self.id, status: .rejected), looser: looser)
            == "✓ Declined p-3. Nothing changed.")
        #expect(ProposalOutcomeText.line(
            UIProposalStatusDTO(id: Self.id, status: .applyFailed, problem: "disk full"), looser: looser)
            .contains("You approved p-3, but rv could not apply it: disk full. Nothing changed; it is still waiting."))
    }

    // MARK: Who is speaking

    /// Review blocker 2: `from` is the proposer's own word.
    @Test func onlyAnExactHostNameSpeaksAndNothingSpeaksAsRv() {
        #expect(ProposalSpeaker(from: "claude").host == .claude)
        #expect(ProposalSpeaker(from: "claude").described == "claude")
        for label in ["rv", " RV ", "rvd", "Rv-daemon", "Claude", "claude code", "root"] {
            let speaker = ProposalSpeaker(from: label)
            #expect(speaker.host == nil)
            #expect(speaker.name == "an agent")
            let trimmed = label.trimmingCharacters(in: .whitespaces)
            #expect(speaker.described == "an agent (calls itself \"\(trimmed)\")")
        }
        #expect(ProposalSpeaker(from: nil).described == "an agent")
        #expect(ProposalSpeaker(from: "  ").described == "an agent")
    }

    @Test func aSheetFromALabelThatReadsAsRvNeverSaysRv() {
        let sheet = ProposalSheet(Self.item(from: "rv"), challengeID: UUID(), now: Self.now)
        #expect(sheet.subtitle.hasPrefix("an agent is waiting"))
        #expect(sheet.agentSaysLabel == "an agent says")
        #expect(sheet.who == "from an agent (calls itself \"rv\") · /Users/chris/rv")
        #expect(sheet.scope.contains("an agent is told no"))
        for text in [sheet.subtitle, sheet.agentSaysLabel, sheet.scope] {
            #expect(text.hasPrefix("rv") == false)
        }
        // And it never gets a banner of its own.
        let asks = GlanceProposalAsk.asks(from: [
            UIProposalSummaryDTO(id: Self.id, from: "rv", title: "turn off 2 packs", status: .waiting, expiresWall: Self.now),
        ])
        #expect(asks[Self.id]?.host == nil)
    }

    @Test func aChangeTooLongToApproveSendsThePersonToTheTerminal() {
        let sheet = ProposalSheet(Self.item(prompt: nil, tooLong: true), challengeID: UUID(), now: Self.now)
        #expect(sheet.canApprove == false && sheet.canReject)
        #expect(sheet.unavailable == "This change is too long to approve here. Use rv proposals approve p-3 in a terminal.")
    }

    @Test func aProposalAnsweredBeforeSaysSo() {
        #expect(ProposalSheet(Self.item(answeredBefore: true), challengeID: UUID(), now: Self.now).answeredBefore
            == "You already answered this one. It is waiting again with the same content.")
        #expect(ProposalSheet(Self.item(), challengeID: UUID(), now: Self.now).answeredBefore == nil)
    }

    // MARK: The reducer

    @Test func bindingOnlyShowsTheSheet() {
        var review = ProposalReview()
        #expect(review.reduce(.openTapped(id: Self.id)) == [.bind(id: Self.id)])
        let bundle = Self.bundle()
        #expect(review.reduce(.bindReplied(id: Self.id, .success(bundle))).isEmpty)
        #expect(review.onSheet == bundle)
    }

    @Test func approveAsksTouchIDWithRvdsReasonForTheTappedChallengeOnly() throws {
        let bundle = Self.bundle()
        let challenge = try #require(bundle.challenge).challengeID
        var review = Self.reviewing(bundle)
        #expect(review.reduce(.approveTapped(challenge: UUID())).isEmpty)
        #expect(review.reduce(.approveTapped(challenge: challenge))
            == [.authenticate(challenge: challenge, reason: Self.prompt)])
        #expect(review.reduce(.authenticated(challenge: challenge, .authenticated))
            == [.complete(UIProposalCompletion(
                challengeID: challenge, id: Self.id, decision: .approve, outcome: .authenticated))])
    }

    @Test func anExpiredProposalOffersNothingAndDenyJustCloses() {
        var review = Self.reviewing(Self.bundle(Self.item(status: .expired, prompt: nil), challenge: nil))
        #expect(review.onSheet?.challenge == nil)
        #expect(review.reduce(.approveTapped(challenge: UUID())).isEmpty)
        #expect(review.reduce(.rejectTapped(challenge: UUID())).isEmpty)
        #expect(review.phase == .idle)
    }

    @Test func denyAnswersWithoutTouchID() throws {
        let bundle = Self.bundle()
        let challenge = try #require(bundle.challenge).challengeID
        var review = Self.reviewing(bundle)
        #expect(review.reduce(.rejectTapped(challenge: challenge))
            == [.complete(UIProposalCompletion(challengeID: challenge, id: Self.id, decision: .reject, outcome: nil))])
        _ = review.reduce(.completeReplied(
            challenge: challenge, .success(UIProposalStatusDTO(id: Self.id, status: .rejected))))
        #expect(review.phase == .answered(id: Self.id, UIProposalStatusDTO(id: Self.id, status: .rejected)))
    }

    @Test func aDeclinedPromptIsReportedAndTheSheetBindsAgain() throws {
        let bundle = Self.bundle()
        let challenge = try #require(bundle.challenge).challengeID
        var review = Self.reviewing(bundle)
        _ = review.reduce(.approveTapped(challenge: challenge))
        #expect(review.reduce(.authenticated(challenge: challenge, .cancelled))
            == [.complete(UIProposalCompletion(
                challengeID: challenge, id: Self.id, decision: .approve, outcome: .cancelled))])
        #expect(review.notice == "Touch ID was cancelled. Nothing changed.")
        #expect(review.reduce(.completeReplied(
            challenge: challenge, .success(UIProposalStatusDTO(id: Self.id, status: .lockedOut))))
            == [.bind(id: Self.id), .list])
        #expect(review.notice == UnlockSheet.lockedOutLine)
    }

    @Test func listFailuresBackOff() {
        var review = ProposalReview()
        #expect(review.pollDelay == .seconds(4))
        for _ in 0..<3 { _ = review.reduce(.listReplied(.failure(.unreachable))) }
        #expect(review.pollDelay == .seconds(32))
        for _ in 0..<10 { _ = review.reduce(.listReplied(.failure(.unreachable))) }
        #expect(review.pollDelay == .seconds(300))
        _ = review.reduce(.listReplied(.success(UIProposalListDTO(items: []))))
        #expect(review.pollDelay == .seconds(4))
    }

    @Test func theRunnerNeverPromptsWithoutATap() async throws {
        let bridge = FakeProposalBridge(bundle: Self.bundle())
        let authenticator = CountingAuthenticator(.authenticated)
        var review = ProposalReview()
        await ProposalReviewRunner.send(.openTapped(id: Self.id), to: &review, bridge: bridge, authenticator: authenticator)
        #expect(authenticator.reasons.withLock { $0 }.isEmpty)
        let challenge = try #require(bridge.bundle.challenge).challengeID
        await ProposalReviewRunner.send(
            .approveTapped(challenge: challenge), to: &review, bridge: bridge, authenticator: authenticator)
        #expect(authenticator.reasons.withLock { $0 } == [Self.prompt])
        #expect(bridge.completions.withLock { $0.map(\.decision) } == [.approve])
    }

    /// The approval left for rvd and its reply was lost: the sheet may not
    /// say nothing changed. A lost reject changes nothing either way.
    @Test func aLostReplyToAnApprovalSaysTheChangeMayHaveGoneThrough() async throws {
        let bridge = FakeProposalBridge(bundle: Self.bundle(), completeError: CancellationError())
        let authenticator = CountingAuthenticator(.authenticated)
        let challenge = try #require(bridge.bundle.challenge).challengeID
        var review = Self.reviewing(bridge.bundle)
        await ProposalReviewRunner.send(
            .approveTapped(challenge: challenge), to: &review, bridge: bridge, authenticator: authenticator)
        #expect(review.notice == UnlockFailure.proposalUnknown.message)

        var rejected = Self.reviewing(bridge.bundle)
        await ProposalReviewRunner.send(
            .rejectTapped(challenge: challenge), to: &rejected, bridge: bridge, authenticator: authenticator)
        #expect(rejected.notice == UnlockFailure.unreachable.message)
        #expect(bridge.completions.withLock { $0.map(\.decision) } == [.approve, .reject])
    }

    // MARK: Banner

    @Test func aBannerOnlyOpensTheSheet() {
        #expect(ProposalNoticeAction.route(actionID: ProposalNoticeAction.review, id: "p-3")
            == ProposalNoticeAction.Route(id: Self.id))
        #expect(ProposalNoticeAction.route(actionID: UnlockNoticeAction.openBanner, id: "p-3")
            == ProposalNoticeAction.Route(id: Self.id))
        #expect(ProposalNoticeAction.route(actionID: UnlockNoticeAction.dismissBanner, id: "p-3") == nil)
        #expect(ProposalNoticeAction.route(actionID: ProposalNoticeAction.review, id: "../x") == nil)
    }

    @Test func oneProposalGetsABannerThatNamesItAndNoChangeText() {
        var etiquette = GlanceEtiquette()
        var empty = GlanceSamples.state(.guarding)
        empty.pending = [:]
        var one = empty
        one.proposalAsks = GlanceProposalAsk.asks(from: [
            UIProposalSummaryDTO(id: Self.id, from: "claude", title: "turn off 2 packs", status: .waiting,
                expiresWall: Self.now),
            UIProposalSummaryDTO(id: ProposalID(number: 4), from: "claude", title: "x", status: .expired,
                expiresWall: Self.now),
        ])
        #expect(one.waitingCount == 1 && one.waitingHosts == [.claude])
        #expect(one.glyph(at: Self.now) == .needsYou)
        let posted = etiquette.plan(from: empty, to: one, now: Self.now).compactMap { action -> GlanceNotice? in
            if case .post(let notice) = action { return notice }
            return nil
        }
        let notice = posted.first
        #expect(posted.count == 1)
        #expect(notice?.proposalID == Self.id)
        #expect(notice?.level == .timeSensitive)
        #expect(notice?.body == "wants to loosen rv · review it in the menu bar")
        #expect(notice?.body.contains("packs") == false)
        var down = one
        down.markDown("gone", at: Self.now)
        #expect(down.proposalAsks.isEmpty)
    }
}

final class FakeProposalBridge: ProposalBridge {
    let bundle: UIProposalChallengeBundleDTO
    let completions = Mutex<[UIProposalCompletion]>([])
    /// Thrown after the answer is taken, as when the reply is lost.
    let completeError: (any Error)?

    init(bundle: UIProposalChallengeBundleDTO, completeError: (any Error)? = nil) {
        self.bundle = bundle
        self.completeError = completeError
    }

    func list() async throws -> UIProposalListDTO { UIProposalListDTO(items: []) }
    func bind(id: ProposalID) async throws -> UIProposalChallengeBundleDTO { bundle }
    func complete(_ completion: UIProposalCompletion) async throws -> UIProposalStatusDTO {
        completions.withLock { $0.append(completion) }
        if let completeError { throw completeError }
        return UIProposalStatusDTO(id: completion.id, status: .approved)
    }
    func release(id: ProposalID) async throws -> UIProposalStatusDTO {
        UIProposalStatusDTO(id: id, status: .waiting)
    }
}
