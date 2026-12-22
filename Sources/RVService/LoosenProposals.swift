import Foundation
import Synchronization
import RVDomain
import RVEngine
import RVHistory
import RVIPC
import RVIsolation
import RVPacks
import RVPolicy

/// Applies one approved loosen to the owner's config. rvd calls it only
/// inside `LoosenProposalService.decide`, after the owner check passed and
/// under the proposal store's lock. Tests swap in a recorder; production
/// uses `live`.
package struct LoosenApplier: Sendable {
    /// Why `change` cannot be applied on this machine (unknown pack, bad
    /// rule id), or nil. Checked when it is filed and again before applying.
    package var problem: @Sendable (PolicyLoosen) -> String?
    /// Writes the change. `authorization` is bound to
    /// `ConfigChangeAudit.authorization` for the write-ahead audit event.
    package var apply: @Sendable (PolicyLoosen, _ authorization: String) throws -> Void

    package init(
        problem: @escaping @Sendable (PolicyLoosen) -> String?,
        apply: @escaping @Sendable (PolicyLoosen, String) throws -> Void
    ) {
        self.problem = problem
        self.apply = apply
    }

    /// Exact pack ids only: what the owner approves is exactly the packs
    /// that go off. The CLI expands a category or preset before filing, so
    /// a pack added to a category later is never turned off by an old
    /// approval. Nil when every id is a bundled pack.
    static func unknownPack(_ packs: [String], home: HomeDirectory? = nil) -> String? {
        guard let index = try? PackLibraries.current(home: home).index else { return "rv cannot read its pack index" }
        let known = Set(index.packIDs.map(\.rawValue))
        return packs.first { known.contains($0) == false }.map { "\($0) is not a pack id" }
    }

    /// The real stores under `home`'s rv config directory.
    package static func live(home: HomeDirectory) -> LoosenApplier {
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        return LoosenApplier(
            problem: { change in
                switch change {
                case .allowRule(let rule, _):
                    return parseAllowlistRuleID(rule) == nil ? "\(rule) is not a rule id (pack:rule)" : nil
                case .packOff(let pack):
                    return unknownPack([pack], home: home)
                case .packsOff(let packs):
                    return unknownPack(packs, home: home)
                case .allowCommand, .safetyNormal:
                    return nil
                }
            },
            apply: { change, authorization in
                try ConfigChangeAudit.$authorization.withValue(authorization) {
                    switch change {
                    case .allowRule(let rule, let reason):
                        guard let ruleID = parseAllowlistRuleID(rule) else {
                            throw LoosenProposalError.invalid("\(rule) is not a rule id")
                        }
                        try AllowlistStore(baseDirectory: configDirectory).pin(
                            AllowlistEntry(selector: .rule(ruleID), reason: reason, addedAt: Date()))
                    case .allowCommand(let command, let reason):
                        let shell = ShellCommand(rawValue: command)
                        try AllowlistStore(baseDirectory: configDirectory).pin(
                            AllowlistEntry(
                                selector: .exactCommand(EvaluationWorld.matchingView(of: shell)),
                                reason: reason,
                                addedAt: Date(),
                                maskedPayloadDigest: maskedPayloadContentDigest(Normalize.maskedSegments(of: shell)),
                                invocationDigest: maskedPayloadContentDigest(Normalize.invocationPrefix(of: shell))))
                    case .safetyNormal:
                        try SafetyStore(configDirectory: configDirectory).saveMachine(.normal)
                    case .packOff(let pack):
                        if let problem = unknownPack([pack], home: home) { throw LoosenProposalError.invalid(problem) }
                        _ = try PacksFacade.disable(home: home, ids: [pack])
                    case .packsOff(let packs):
                        if let problem = unknownPack(packs, home: home) { throw LoosenProposalError.invalid(problem) }
                        _ = try PacksFacade.disable(home: home, ids: packs)
                    }
                }
            })
    }
}

/// One owner prompt per proposal at a time, and at most one per
/// `interval` for the same proposal.
final class ProposalPromptLimiter: Sendable {
    static let interval = ProposalPrompts.interval
    private let state = Mutex(ProposalPrompts())

    func begin(_ id: ProposalID, now: Date) -> Bool {
        state.withLock { $0.begin(id, now: now) }
    }

    func end(_ id: ProposalID) {
        state.withLock { $0.end(id) }
    }
}

/// The limiter's rule as a pure value (`ProposalPromptLawTests`).
struct ProposalPrompts: Sendable, Equatable {
    static let interval: TimeInterval = 10

    private(set) var inFlight: Set<ProposalID> = []
    private(set) var last: [ProposalID: Date] = [:]

    /// True when a prompt for `id` may start now: none is showing and the
    /// last began at least `interval` ago (or the clock went back).
    mutating func begin(_ id: ProposalID, now: Date) -> Bool {
        if inFlight.contains(id) { return false }
        if let last = last[id], now.timeIntervalSince(last) < Self.interval, now >= last { return false }
        inFlight.insert(id)
        last[id] = now
        return true
    }

    mutating func end(_ id: ProposalID) {
        inFlight.remove(id)
    }
}

/// rvd's side of loosen proposals (F2). Filing, listing and declining
/// loosen nothing and need only a kernel-attested peer. Approving needs
/// the device owner at rvd's own check (`OwnerPresence`), with a prompt
/// rvd builds from the stored row, and applies only the row whose content
/// still hashes to what the caller showed the owner.
///
/// No caller can apply a loosen any other way: there is no method that
/// takes a change and applies it, and `decide` applies only a stored row.
package struct LoosenProposalService: Sendable {
    package let store: LoosenProposalStore?
    package let applier: LoosenApplier?
    package let publish: @Sendable (LiveEventPayload, Date) -> Void
    let prompts = ProposalPromptLimiter()

    package init(
        store: LoosenProposalStore?, applier: LoosenApplier?,
        publish: @escaping @Sendable (LiveEventPayload, Date) -> Void
    ) {
        self.store = store
        self.applier = applier
        self.publish = publish
    }

    // MARK: - Methods

    package func propose(
        _ params: ProposeLoosenParams, context: AuthenticatedRequestContext = .unauthenticated, now: Date
    ) async -> ProposeLoosenReply {
        guard let store, let applier else { return ProposeLoosenReply(outcome: .unavailable) }
        for label in [params.from, params.cwd] {
            if let label, label.utf8.count > ProposeLoosenParams.maxLabelBytes {
                return ProposeLoosenReply(outcome: .invalid, problem: "a label is longer than \(ProposeLoosenParams.maxLabelBytes) bytes")
            }
        }
        if let problem = params.change.problem ?? applier.problem(params.change) {
            return ProposeLoosenReply(outcome: .invalid, problem: problem)
        }
        let filed = await Self.offActor { () throws(LoosenProposalError) in
            try store.propose(
                params.change, from: params.from, cwd: params.cwd, proposer: Self.proposer(of: context), now: now)
        }
        switch filed {
        case .success(let result):
            for expired in result.expired { announce(expired, at: now) }
            if result.created { announce(result.proposal, at: now) }
            return ProposeLoosenReply(outcome: .filed, proposal: Self.item(result.proposal), created: result.created)
        case .failure(.invalid(let problem)):
            return ProposeLoosenReply(outcome: .invalid, problem: problem)
        case .failure(.full):
            return ProposeLoosenReply(outcome: .full)
        case .failure:
            return ProposeLoosenReply(outcome: .unavailable)
        }
    }

    package func list(_ params: ListProposalsParams, now: Date) async -> ListProposalsReply {
        guard let store else { return ListProposalsReply(proposals: [], readable: false) }
        let listed = await Self.offActor { () throws(LoosenProposalError) in try store.list(now: now) }
        guard case .success(let result) = listed else { return ListProposalsReply(proposals: [], readable: false) }
        for expired in result.expiredNow { announce(expired, at: now) }
        let rows = params.includeDecided ? result.all : result.all.filter { $0.status == .pending }
        return ListProposalsReply(proposals: rows.map(Self.item))
    }

    /// Every stored row, swept for expiry (and the expiries announced), or
    /// nil when the store cannot be read. The menu bar's review reads
    /// from here so it shows only what rvd itself stored.
    package func records(now: Date) async -> [LoosenProposal]? {
        guard let store else { return nil }
        let listed = await Self.offActor { () throws(LoosenProposalError) in try store.list(now: now) }
        guard case .success(let result) = listed else { return nil }
        for expired in result.expiredNow { announce(expired, at: now) }
        return result.all
    }

    /// Approve or decline. `confirm` is rvd's owner check
    /// (`OwnerPresence.confirm` plus its audit record): true only when the
    /// owner approved `prompt` and the approval was recorded.
    package func decide(
        _ params: DecideProposalParams,
        now: @escaping @Sendable () -> Date,
        declineNeedsOwner: Bool = false,
        limitsPrompts: Bool = true,
        confirm: @Sendable (_ prompt: String) async -> (approved: Bool, reply: ConfirmOwnerActionReply)
    ) async -> DecideProposalReply {
        guard let store, let applier else { return DecideProposalReply(outcome: .unavailable) }
        // What the owner is asked about comes from the stored row, checked
        // against the hash the caller showed, before any prompt.
        let shown = await Self.offActor { () throws(LoosenProposalError) -> LoosenProposal in
            let listed = try store.list(now: now())
            return try LoosenProposalLedger.pending(params.id, shownHash: params.contentHash, in: listed.all)
        }
        let record: LoosenProposal
        switch shown {
        case .success(let found): record = found
        case .failure(let error): return await refusal(error, id: params.id, store: store, now: now())
        }
        switch params.decision {
        case .reject:
            // Where the password is the authority, a decline needs it too:
            // no other process may decline the owner's proposals.
            if declineNeedsOwner {
                let owner = await confirm(Self.declinePrompt(for: record))
                guard owner.approved else {
                    return DecideProposalReply(outcome: .ownerRefused, proposal: Self.item(record), owner: owner.reply)
                }
            }
            let declined = await Self.offActor { () throws(LoosenProposalError) -> (LoosenProposal, [LoosenProposal]) in
                try store.update { records throws(LoosenProposalError) in
                    let result = try LoosenProposalLedger.decide(
                        params.id, shownHash: params.contentHash, to: .rejected, declineReason: params.reason,
                        records: records, now: now())
                    return ((result.proposal, result.expired), result.records)
                }
            }
            switch declined {
            case .success(let (row, expired)):
                for other in expired { announce(other, at: now()) }
                announce(row, at: now())
                return DecideProposalReply(outcome: .rejected, proposal: Self.item(row))
            case .failure(let error):
                return await refusal(error, id: params.id, store: store, now: now())
            }
        case .approve:
            // Never ask the owner about a change rvd could not apply.
            if let problem = applier.problem(record.change) {
                return DecideProposalReply(outcome: .invalid, proposal: Self.item(record), problem: problem)
            }
            // One prompt per proposal at a time, and not again within
            // `promptInterval`: a caller cannot keep the owner's prompt up.
            if limitsPrompts {
                guard prompts.begin(record.id, now: now()) else {
                    return DecideProposalReply(
                        outcome: .ownerRefused, proposal: Self.item(record), owner: ConfirmOwnerActionReply(outcome: .busy))
                }
            }
            let owner = await confirm(Self.prompt(for: record))
            if limitsPrompts { prompts.end(record.id) }
            guard owner.approved else {
                return DecideProposalReply(outcome: .ownerRefused, proposal: Self.item(record), owner: owner.reply)
            }
            let authorization = Self.authorization(presence: owner.reply.presence, id: record.id)
            // Compare-and-set under the store lock, then apply, then save:
            // a row that changed while the owner read the prompt is refused,
            // and a failed apply leaves the row pending.
            let applied = await Self.offActor { () throws(LoosenProposalError) -> (LoosenProposal, [LoosenProposal]) in
                try store.update { records throws(LoosenProposalError) in
                    let result = try LoosenProposalLedger.decide(
                        params.id, shownHash: params.contentHash, to: .approved, records: records, now: now())
                    do {
                        try applier.apply(result.proposal.change, authorization)
                    } catch {
                        throw .applyFailed(Self.applyProblem(error))
                    }
                    return ((result.proposal, result.expired), result.records)
                }
            }
            switch applied {
            case .success(let (row, expired)):
                for other in expired { announce(other, at: now()) }
                announce(row, at: now())
                return DecideProposalReply(outcome: .approved, proposal: Self.item(row), owner: owner.reply)
            case .failure(.applyFailed(let problem)):
                return DecideProposalReply(
                    outcome: .applyFailed, proposal: Self.item(record), owner: owner.reply, problem: problem)
            case .failure(let error):
                return await refusal(error, id: params.id, store: store, now: now())
            }
        }
    }

    // MARK: - Pure helpers

    /// rvd's prompt for approving `record`: rv's words for the change and
    /// the fingerprint `rv proposals` shows, never the agent's text.
    /// Escaped for an approval prompt. A change too long to show whole is
    /// shown from its start, marked cut, with the fingerprint that names
    /// all of it (`rv proposals <id>` prints it whole); the prompt never
    /// claims the terminal showed anything.
    package static func prompt(for record: LoosenProposal) -> String {
        "approve rv proposal \(record.id): \(fitted(record)) [\(record.fingerprint)]"
    }

    /// rvd's prompt for declining `record` (password platforms only).
    package static func declinePrompt(for record: LoosenProposal) -> String {
        "decline rv proposal \(record.id): \(fitted(record)) [\(record.fingerprint)]"
    }

    /// The looser line as every owner prompt shows it: escaped, and cut
    /// with a marker only when too long to show whole.
    package static func fitted(_ record: LoosenProposal) -> String {
        let looser = DisplayedText.approvalField(record.change.looser)
        let frame = "decline rv proposal \(record.id):  [\(record.fingerprint)]".unicodeScalars.count
        let budget = ConfirmOwnerActionParams.maxSummaryBytes - frame
        guard looser.unicodeScalars.count > budget else { return looser }
        let marker = "… (cut; rv proposals \(record.id) shows all of it)"
        let keep = max(0, budget - marker.unicodeScalars.count)
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: looser.unicodeScalars.prefix(keep))
        return String(scalars) + marker
    }

    /// Who filed, for the per-proposer cap, from what the kernel says about
    /// the connection, never from the caller's own `from` label: the audit
    /// session on macOS (audit token), the process session on Linux
    /// (`getsid` of the attested pid), else the pid. Nil without a peer.
    package static func proposer(of context: AuthenticatedRequestContext) -> String? {
        guard let evidence = context.peer?.evidence else { return nil }
        if let token = evidence.auditToken, token.count == 32 {
            // audit_token_t: auid, euid, egid, ruid, rgid, pid, asid, pidversion.
            // Little-endian, as the kernel writes it on every platform rv runs on.
            let asid = token.dropFirst(24).prefix(4).enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
            return "asid:\(asid)"
        }
        #if os(Linux)
        let session = getsid(evidence.processID)
        if session > 0 { return "sid:\(session)" }
        #endif
        return "pid:\(evidence.processID)"
    }

    package static func authorization(presence: ConfirmOwnerActionReply.Presence?, id: ProposalID) -> String {
        let how = switch presence {
        case .password: "login password, checked by rvd"
        case .menuBar: "Touch ID or password in the rv menu bar"
        case .daemonPrompt, nil: "Touch ID or password at rvd's prompt"
        }
        return "owner (\(how)), proposal \(id)"
    }

    package static func item(_ record: LoosenProposal) -> ProposalItem {
        ProposalItem(
            id: record.id, change: record.change, from: record.from, cwd: record.cwd,
            createdAtMs: milliseconds(record.createdAt), contentHash: record.contentHash, status: record.status,
            decidedAtMs: record.decidedAt.map(milliseconds), declineReason: record.declineReason)
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        let ms = (date.timeIntervalSince1970 * 1000).rounded()
        guard ms.isFinite, abs(ms) < 9.2e18 else { return 0 }
        return Int64(ms)
    }

    private static func applyProblem(_ error: Error) -> String {
        switch error {
        case let unrecorded as ConfigChangeUnrecorded: return unrecorded.description
        case OwnerConfigWriteError.unreadable: return "the config file it changes cannot be read; fix or remove it first"
        case OwnerConfigWriteError.unwritable: return "the config file it changes cannot be written"
        case LoosenProposalError.invalid(let problem): return problem
        default: return "the change could not be written"
        }
    }

    private func announce(_ record: LoosenProposal, at time: Date) {
        publish(
            .proposal(LiveProposal(id: record.id, status: record.status, kind: record.change.kind, from: record.from)),
            time)
    }

    private func refusal(
        _ error: LoosenProposalError, id: ProposalID, store: LoosenProposalStore, now: Date
    ) async -> DecideProposalReply {
        let current = await Self.offActor { () throws(LoosenProposalError) in
            try store.list(now: now).all.last(where: { $0.id == id })
        }
        let item = (try? current.get()).flatMap { $0 }.map(Self.item)
        switch error {
        case .notFound: return DecideProposalReply(outcome: .notFound)
        case .notPending: return DecideProposalReply(outcome: .notPending, proposal: item)
        case .changed: return DecideProposalReply(outcome: .changed, proposal: item)
        case .invalid(let problem): return DecideProposalReply(outcome: .invalid, proposal: item, problem: problem)
        case .applyFailed(let problem): return DecideProposalReply(outcome: .applyFailed, proposal: item, problem: problem)
        case .full, .unavailable: return DecideProposalReply(outcome: .unavailable)
        }
    }

    /// Store work takes file locks: off the `ServiceRuntime` actor, which
    /// hook evaluation also enters.
    private static func offActor<T: Sendable>(
        _ body: @escaping @Sendable () throws(LoosenProposalError) -> T
    ) async -> Result<T, LoosenProposalError> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do throws(LoosenProposalError) {
                    continuation.resume(returning: .success(try body()))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
    }
}
