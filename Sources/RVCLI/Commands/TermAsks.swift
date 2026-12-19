import ArgumentParser
import Foundation
import RVDomain
import RVMCP
import RVPolicy
import RVService
import RVTerm
import RVIPC

/// What Needs you lists, and what `a` and `d` do for each kind (J3).
///
/// rv term adds no approval path. A request is answered only by the rv
/// command a person would type for it, run in this process on the owner's
/// terminal with no agent marker (`Term.canAnswer`), so that command's own
/// gates apply: the terminal check, then the owner check (Touch ID, or the
/// login password rvd verifies). An approval meets rvd's check, which rvd
/// takes only from the rv CLI installed beside it; a decline meets the
/// same check, asked here where rvd would take it without one
/// (`TermAnswerRun.declineChecksOwnerHere`). Where no such command can
/// answer from here, the key shows what to type instead.
enum TermAsks {
    /// Every request waiting, oldest first. Reads files only; never writes
    /// and never asks rvd.
    static func read(configDirectory: URL, rows: [TermRow], now: Date) -> [TermAsk] {
        let proposals = LoosenProposalStore(configDirectory: configDirectory).pendingSnapshot(now: now).map(proposal)
        let stops = AllowOnceStore(baseDirectory: configDirectory).stopsWaitingSnapshot(now: now)
            .map { unlock($0, stop: stop(for: $0, in: rows)) }
        let pending = PendingApprovalStore(baseDirectory: configDirectory).awaitingSnapshot(now: now).map(pendingApproval)
        // The five-word cut's one queue: paused MCP tool calls wait here
        // too. `peekPending` takes no lock and writes nothing.
        let toolCalls = MCPApprovalStore(configDirectory: configDirectory, signing: .unavailable, clock: { now })
            .peekPending().filter { isPlainID($0.id) }.map(mcpToolCall)
        return (proposals + stops + pending + toolCalls).sorted { $0.since < $1.since }
    }

    /// The owner check `a` meets on this platform.
    static var check: String {
        #if canImport(LocalAuthentication)
        "Touch ID"
        #else
        "password"
        #endif
    }

    // MARK: - Kinds

    static let proposalPrefix = "proposal:"

    /// A loosen an agent proposed (F2). `a` and `d` run
    /// `rv proposals approve|reject <id>`.
    static func proposal(_ item: LoosenProposal) -> TermAsk {
        let words = "\(CommandVocabulary.program) \(ProposalsCommand.name)"
        var detail: [String] = []
        if let reason = item.change.reason { detail.append("\u{201C}\(DisplayedText.field(reason))\u{201D}") }
        if let cwd = item.cwd { detail.append("in \(DisplayedText.field(cwd))") }
        return TermAsk(
            id: proposalPrefix + item.id.rawValue,
            agent: item.from.map(DisplayedText.field) ?? "an agent",
            summary: "asks that \(DisplayedText.field(item.change.looser))",
            since: item.createdAt, kind: "Proposal",
            detail: detail.isEmpty ? nil : detail.joined(separator: " · "),
            allowLabel: "Approve",
            allow: .run("\(words) approve \(item.id)"),
            deny: .run("\(words) reject \(item.id)"),
            check: check)
    }

    /// A command rv stopped with an unlock code (K2's ask). rv keeps only
    /// the code's hash, so rv term cannot redeem it: `a` shows the command
    /// with the code to type, and `d` leaves the command stopped (the code
    /// stays good until it expires).
    static func unlock(_ row: AllowOnceListRow, stop: TermRow?) -> TermAsk {
        let agent = stop?.agent ?? "an agent"
        // The decision log keeps more of the command than the unlock row's
        // short redaction does.
        let command = stop.map { DisplayedText.field($0.text) }
            ?? [row.invocationDisplay, row.commandRedacted].compactMap { $0 }.map(DisplayedText.field).joined(separator: " ")
        return TermAsk(
            id: "unlock:" + row.codeHash, agent: agent, summary: "asks to run \(command)", since: row.createdAt,
            kind: "Allow once", detail: "in \(DisplayedText.field(row.cwd.rawValue))",
            allowLabel: "Allow once",
            allow: .tell("Type the code from \(agent)'s stop", command: "\(CommandVocabulary.Alias.unlock.invocation) <code>"),
            deny: .leave("Left stopped: \(agent) can't run it"))
    }

    /// A host ask or a network proposal from rvd's pending list. Neither
    /// has a terminal answer rv term can run: a host ask is answered in
    /// the agent's own window, a network one with `rv egress`.
    static func pendingApproval(_ record: PendingApproval) -> TermAsk {
        let item = PendingListProjection.item(from: record)
        let agent = item.host.rawValue
        if EgressProposal.isNetworkProposal(record) {
            let words = "\(CommandVocabulary.program) \(CommandVocabulary.Command.egress.rawValue)"
            return TermAsk(
                id: "pending:" + record.id.rawValue, agent: agent, summary: "asks for: \(item.actionKind)",
                since: record.createdAt, kind: "Egress", detail: "in \(item.folder)", allowLabel: "Allow",
                allow: .tell("Allow it at your terminal", command: "\(words) approve \(record.id.rawValue)"),
                deny: .tell("Deny it at your terminal", command: "\(words) deny \(record.id.rawValue) --reason \"…\""))
        }
        return TermAsk(
            id: "pending:" + record.id.rawValue, agent: agent, summary: "asks for: \(item.actionKind)",
            since: record.createdAt, detail: "in \(item.folder)",
            allow: .tell("Answer \(agent) where it asked"), deny: .tell("Answer \(agent) where it asked"))
    }

    /// An id rv's gateway could have written (8 hex digits today): letters,
    /// digits and `-`, at most 64. Any other row was not written by rv and
    /// is left off, so the command shown to type never holds extra words.
    static func isPlainID(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count) && id.utf8.allSatisfy { byte in
            (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) || byte == UInt8(ascii: "-")
        }
    }

    /// An MCP tool call rv's gateway paused for a person (`rv mcp
    /// pending`). rv term runs neither answer: `rv mcp approve` asks for
    /// the owner itself, so both keys show the command to type.
    static func mcpToolCall(_ request: MCPApprovalRequest) -> TermAsk {
        let words = "\(CommandVocabulary.program) \(CommandVocabulary.Command.mcp.rawValue)"
        let id = DisplayedText.field(request.id)
        return TermAsk(
            id: "mcp:" + request.id, agent: DisplayedText.field(request.server),
            summary: "asks to call \(DisplayedText.field(request.tool))", since: request.requestedAt, kind: "MCP",
            allowLabel: "Allow",
            allow: .tell("Allow it at your terminal", command: "\(words) approve \(id)"),
            deny: .tell("Deny it at your terminal", command: "\(words) deny \(id)"))
    }

    /// The stop a code was issued on: the one stopped row under the same
    /// rule within 10 s of it. Two or more such stops could be different
    /// agents', so then none is named.
    static func stop(for row: AllowOnceListRow, in rows: [TermRow]) -> TermRow? {
        guard let rule = row.ruleID?.rawValue else { return nil }
        let near = rows.filter {
            $0.event == .stopped && $0.isLogged && $0.rule == rule && abs($0.time.timeIntervalSince(row.createdAt)) <= 10
        }
        return near.count == 1 ? near.first : nil
    }
}

/// Runs a request rv term's reducer named: exactly the rv command shown on
/// the card, in this process, with its own gates.
enum TermAnswerRun {
    struct Outcome: Equatable {
        var ok: Bool
        var line: String
    }

    /// Whether `d` needs the owner check here before it declines. On
    /// macOS rvd prompts for approvals itself and takes a decline without
    /// one, so rv term asks for Touch ID or the password first, as `a`
    /// meets rvd's. Elsewhere rvd checks the login password for a decline
    /// too (`ProposalsRun.ownerProof`), so a second check would only ask
    /// twice.
    /// A decline only makes rv stricter: no Touch ID for it anywhere
    /// (Chris, 19 Dec: no Touch ID unless it protects something).
    static var declineChecksOwnerHere: Bool { false }

    static func perform(_ request: TermRequest, declineChecksOwner: Bool = declineChecksOwnerHere) async -> Outcome {
        guard request.askID.hasPrefix(TermAsks.proposalPrefix),
            let id = ProposalID(rawValue: String(request.askID.dropFirst(TermAsks.proposalPrefix.count)))
        else {
            return Outcome(ok: false, line: "rv term cannot answer this one; nothing changed")
        }
        do {
            switch request.decision {
            case .allow:
                let command = try ProposalsApprove.parse([id.rawValue])
                try await command.run()
                return Outcome(ok: true, line: "Approved \(id)")
            case .deny:
                let command = try ProposalsReject.parse([id.rawValue])
                if declineChecksOwner {
                    // The command's terminal gate first, so off a terminal
                    // no prompt is ever shown.
                    try ProposalsRun.requireOwnerTerminal(command: "\(ProposalsCommand.name) reject", format: command.format)
                    try await CLIOwnerAuth.requireAuthenticated(reason: "decline rv proposal \(id)")
                }
                try await command.run()
                return Outcome(ok: true, line: "Declined \(id). Nothing changed")
            }
        } catch {
            let verb = request.decision == .allow ? "approved" : "declined"
            return Outcome(ok: false, line: "\(id) was not \(verb); nothing changed")
        }
    }
}
