import Foundation
import RVDomain
import RVHistory

/// One `judge-log.jsonl` row as `rv tune` reads it. The judge log keeps no
/// command text, only a hash and, since rv tune, the hook call's id
/// (`call`), which names the decision-log row that has the command.
struct JudgeNote: Equatable, Sendable {
    /// What the judge's score came to at the thresholds in force.
    enum Action: String, Equatable, Sendable {
        case allow, review, block
    }

    /// Second precision, as the judge log writes it.
    var time: Date
    /// Nil when the judge gave no score (safe lane, no bundle, unavailable).
    var action: Action?
    var risk: Double?
    var checkpoint: String?
    var call: String?

    /// The judge worried: it would have stopped the command or asked a person.
    var worried: Bool { action == .block || action == .review }

    /// A row of a hook or CLI call. Nil for a peek (`rv why`, `rv check`),
    /// the late answer to a call already logged (`lateOf`), and anything
    /// that does not parse.
    static func parse(_ line: Data) -> JudgeNote? {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let stamp = object["ts"] as? String,
              let time = try? Date(stamp, strategy: Date.ISO8601FormatStyle())
        else { return nil }
        if object["peek"] as? Bool == true || object["lateOf"] as? Bool == true { return nil }
        let risk = (object["risk"] as? NSNumber).map(\.doubleValue).flatMap { $0.isFinite ? $0 : nil }
        return JudgeNote(
            time: time,
            action: (object["action"] as? String).flatMap(Action.init(rawValue:)),
            risk: risk.map { min(max($0, 0), 1) },
            checkpoint: (object["checkpoint"] as? String).flatMap { $0.isEmpty ? nil : DisplayedText.field($0) },
            call: (object["call"] as? String).flatMap(DecisionStamp.validID)
        )
    }

    /// Every row in a judge-log tail, oldest first.
    static func parseAll(_ data: Data) -> [JudgeNote] {
        data.split(separator: UInt8(ascii: "\n")).compactMap { parse(Data($0)) }
    }
}

/// What the judge thought of a command: stop it, or ask a person.
enum TuneWorry: String, Equatable, Sendable, Comparable {
    case review
    case block

    init?(rule: String?) {
        guard let rule, let id = RuleID(rawValue: rule), let judge = JudgeRule(id) else { return nil }
        self = judge == .block ? .block : .review
    }

    init?(_ action: JudgeNote.Action?) {
        switch action {
        case .block: self = .block
        case .review: self = .review
        case .allow, nil: return nil
        }
    }

    static func < (lhs: TuneWorry, rhs: TuneWorry) -> Bool { lhs == .review && rhs == .block }
}

/// One command the judge worried about this week, as `rv tune` asks about it.
struct TuneCall: Equatable, Sendable {
    /// Redacted, as the decision log keeps it (`DecisionRedaction`).
    var command: String
    var host: String
    /// The most the judge wanted to do with it this week.
    var worry: TuneWorry
    /// The latest score the judge gave it; nil when no judge-log row pairs.
    var risk: Double?
    var checkpoint: String?
    /// How many calls this week the judge worried about it.
    var seen: Int
    /// It really did not run at least once (a live judge), not a note.
    var stopped: Bool
    /// The person unlocked a judge stop of it (`rv unlock`, allow-once).
    var unlocked: Bool
    var lastSeen: Date

    /// How much one answer about it is worth to the judge's retrain:
    /// an unlock (the person already said it was fine) first, then a
    /// command the judge keeps flagging, then a score near the middle
    /// (the judge was unsure). Higher first.
    var informativeness: Double {
        var score = unlocked ? 100.0 : 0
        score += Double(min(seen, 5) - 1) * 10
        if let risk { score += 20 * (1 - abs(risk - 0.5) * 2) }
        return score
    }
}

/// What `rv tune` reads, already loaded.
struct TuneEvidence: Sendable {
    /// Decision-log rows from the window (`DecisionLog.records`).
    var decisions: [DecisionRecord]
    /// Judge-log rows from the window.
    var notes: [JudgeNote]
    /// `command.override` audit events from the window.
    var overrides: [AuditEvent]
    /// Commands already answered, in any week.
    var answered: Set<String>
}

/// Picks this week's judge calls to ask about. Pure.
enum TuneSelection {
    /// Cards per run (the frame's five).
    static let limit = 5
    /// How far a judge-log row (second precision) may sit from its
    /// decision row when they pair on time.
    static let pairing: TimeInterval = 2
    /// `detail.override` of a `command.override` row an unlock wrote
    /// (`GatedEvaluate` names `.allowOnce` so).
    static let unlockOverride = "allowOnce"

    static func calls(_ evidence: TuneEvidence, home: HomePath?, limit: Int = limit) -> [TuneCall] {
        let ranked = candidates(evidence, home: home).sorted { lhs, rhs in
            if lhs.informativeness != rhs.informativeness { return lhs.informativeness > rhs.informativeness }
            if lhs.lastSeen != rhs.lastSeen { return lhs.lastSeen > rhs.lastSeen }
            return lhs.command < rhs.command
        }
        return Array(ranked.prefix(max(0, limit)))
    }

    /// Every command the judge worried about, one per command, not yet answered.
    static func candidates(_ evidence: TuneEvidence, home: HomePath?) -> [TuneCall] {
        let shell = evidence.decisions.filter { $0.tool == .bash && ($0.command?.isEmpty == false) }
        var sightings: [Int: Sighting] = [:]
        for (index, row) in shell.enumerated() {
            if row.verdict == .denied, let worry = TuneWorry(rule: row.rule) {
                sightings[index] = Sighting(worry: worry, stopped: true)
            } else if row.verdict == .allowed, let worry = TuneWorry(rule: row.wouldBe?.rule) {
                sightings[index] = Sighting(worry: worry, stopped: false)
            }
        }
        for (note, index) in pairs(evidence.notes, with: shell) {
            guard let worry = TuneWorry(note.action) else { continue }
            var sighting = sightings[index] ?? Sighting(worry: worry, stopped: false)
            sighting.worry = max(sighting.worry, worry)
            sighting.risk = note.risk ?? sighting.risk
            sighting.checkpoint = note.checkpoint ?? sighting.checkpoint
            sightings[index] = sighting
        }
        // The retry an unlock let through is a judge call too: its
        // override names the judge rule, its decision row the command.
        // Only an unlock (allow-once) is the person saying it was fine; an
        // allowlist entry, rebase recovery or contained delete is not.
        for override in evidence.overrides where override.detail["override"] == unlockOverride {
            guard let worry = TuneWorry(rule: override.subject),
                  let index = unique(in: shell, near: override.time, host: override.detail["host"])
            else { continue }
            var sighting = sightings[index] ?? Sighting(worry: worry, stopped: true)
            sighting.worry = max(sighting.worry, worry)
            sighting.unlocked = true
            sightings[index] = sighting
        }
        var byCommand: [String: TuneCall] = [:]
        for index in sightings.keys.sorted() {
            guard let sighting = sightings[index], let raw = shell[index].command else { continue }
            let row = shell[index]
            let command = DecisionRedaction.command(raw, home: home)
            guard command.isEmpty == false, evidence.answered.contains(command) == false else { continue }
            guard var call = byCommand[command] else {
                byCommand[command] = TuneCall(
                    command: command, host: row.host.rawValue, worry: sighting.worry, risk: sighting.risk,
                    checkpoint: sighting.checkpoint, seen: 1, stopped: sighting.stopped,
                    unlocked: sighting.unlocked, lastSeen: row.time)
                continue
            }
            // Rows are oldest first: a later score replaces an earlier one.
            call.seen += 1
            call.worry = max(call.worry, sighting.worry)
            call.stopped = call.stopped || sighting.stopped
            call.unlocked = call.unlocked || sighting.unlocked
            if let risk = sighting.risk {
                call.risk = risk
                call.checkpoint = sighting.checkpoint ?? call.checkpoint
            }
            if row.time >= call.lastSeen {
                call.lastSeen = row.time
                call.host = row.host.rawValue
            }
            byCommand[command] = call
        }
        return Array(byCommand.values)
    }

    /// Judge-log rows paired with the shell decision row of the same call:
    /// by the call's id when the row carries one. A row without one pairs
    /// on time only when it is from before rvd tagged judge-log rows
    /// (older than the first tagged row), and only with a decision row
    /// that has no id either. That an rvd old enough to write untagged
    /// rows minted no decision ids holds only because decision-row ids and
    /// judge-log call tagging ship in the same release; if one ships
    /// without the other, this rule must change. Rows from the agent door (`evaluateAgent`) carry no call and have no decision
    /// row, so they must never land on a nearby hook command. Even then a
    /// row pairs only when one decision is near it and that decision no
    /// other row (a busy second pairs nothing rather than guess).
    static func pairs(_ notes: [JudgeNote], with shell: [DecisionRecord]) -> [(JudgeNote, Int)] {
        var byID: [String: Int] = [:]
        for (index, row) in shell.enumerated() {
            if let id = row.id { byID[id] = index }
        }
        let firstTagged = notes.filter { $0.call != nil }.map(\.time).min()
        let untagged = shell.indices.filter { shell[$0].id == nil }
        var paired: [(JudgeNote, Int)] = []
        var claimedByID = Set<Int>()
        var onTime: [(JudgeNote, [Int])] = []
        for note in notes {
            if let call = note.call {
                if let index = byID[call] {
                    paired.append((note, index))
                    claimedByID.insert(index)
                }
                continue
            }
            if let firstTagged, note.time >= firstTagged { continue }
            onTime.append((note, untagged.filter { abs(shell[$0].time.timeIntervalSince(note.time)) <= pairing }))
        }
        var claims: [Int: Int] = [:]
        for (_, candidates) in onTime {
            for index in candidates { claims[index, default: 0] += 1 }
        }
        for (note, candidates) in onTime {
            guard candidates.count == 1, let index = candidates.first,
                  claims[index] == 1, claimedByID.contains(index) == false
            else { continue }
            paired.append((note, index))
        }
        return paired
    }

    /// Shell rows within `pairing` of `time`.
    static func near(_ time: Date, in shell: [DecisionRecord]) -> [Int] {
        shell.indices.filter { abs(shell[$0].time.timeIntervalSince(time)) <= pairing }
    }

    /// The one allowed shell row of `host` near `time`, or nil.
    static func unique(in shell: [DecisionRecord], near time: Date, host: String?) -> Int? {
        let matches = near(time, in: shell).filter { index in
            shell[index].verdict == .allowed && (host == nil || shell[index].host.rawValue == host)
        }
        return matches.count == 1 ? matches.first : nil
    }

    private struct Sighting {
        var worry: TuneWorry
        var stopped: Bool
        var risk: Double?
        var checkpoint: String?
        var unlocked = false
    }
}
