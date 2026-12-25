import Foundation
import RVDomain
import RVHistory
import RVTestLaws
import Testing
@testable import RVTerm

/// Pairing audit events with decision rows looks only at the rows within
/// `pairingWindow`. These hold it to the plain search over every row it
/// replaced, and to work that does not grow with the week.
@Suite("Stream pairing", .timeLimit(.minutes(1)))
struct TermPairingTests {
    static let now = TermScreenTests.now
    static let calendar = TermScreenTests.calendar

    /// `TermState`'s rows as the search over every row built them.
    struct EveryRow {
        var rows: [TermRow] = []
        var nextID = 1

        static func near(_ a: Date, _ b: Date) -> Bool { abs(a.timeIntervalSince(b)) <= TermState.pairingWindow }

        mutating func insert(_ new: TermRow) {
            var row = new
            if TermPairingTests.now.timeIntervalSince(row.time) < 10 { row.arrived = TermPairingTests.now }
            row.id = nextID
            nextID += 1
            if let last = rows.last, last.time > row.time {
                rows.insert(row, at: rows.lastIndex(where: { $0.time <= row.time }).map { $0 + 1 } ?? 0)
            } else {
                rows.append(row)
            }
        }

        mutating func trim() {
            if rows.count > TermState.rowLimit { rows.removeFirst(rows.count - TermState.rowLimit) }
        }

        mutating func absorb(decisions: [DecisionRecord]) {
            for record in decisions {
                let event: TermEvent = record.verdict == .allowed ? .ran : .stopped
                var row = TermRow(
                    time: record.time, event: event, agent: TermState.agentName(record.host),
                    text: TermState.text(of: record), cwd: record.cwd, rule: record.rule)
                if let index = rows.firstIndex(where: {
                    !$0.isLogged && Self.near($0.time, record.time)
                        && ($0.event == .wouldStop && event == .ran || $0.event == .stopped && event == .stopped)
                }) {
                    row.event = rows[index].event
                    row.rule = rows[index].rule ?? row.rule
                    rows.remove(at: index)
                }
                insert(row)
            }
            trim()
        }

        mutating func absorb(audit events: [AuditEvent]) {
            for mark in events.compactMap(TermMark.init) {
                let event: TermEvent = mark.verdict == .stopped ? .stopped : .wouldStop
                let wanted: TermEvent = mark.verdict == .stopped ? .stopped : .ran
                let index = rows.lastIndex(where: {
                    $0.event == wanted && $0.isLogged && Self.near($0.time, mark.time)
                        && (wanted != .stopped || $0.rule == mark.rule)
                })
                if let index {
                    guard event == .wouldStop else { continue }
                    rows[index].event = .wouldStop
                    rows[index].rule = mark.rule
                } else {
                    insert(TermRow(time: mark.time, event: event, agent: mark.agent ?? "terminal",
                                   text: mark.path.map { "file \($0)" } ?? TermRow.notLogged, rule: mark.rule))
                }
            }
            trim()
        }
    }

    static let rules = ["core.git:reset-hard", "core.filesystem:rm-rf"]

    /// Reads that mix both logs, with many equal times, times exactly on
    /// the window's edge, audit rows whose command comes later (or never),
    /// and rows older than ones already shown.
    @Test(arguments: 0..<30)
    func rowsMatchTheSearchOverEveryRow(seed: UInt64) {
        var random = SplitMix64(seed: seed)
        var state = TermState(now: Self.now, mode: .watching, calendar: Self.calendar)
        var plain = EveryRow()
        // A narrow span makes rows collide; a wide one leaves them alone.
        let span = [6, 60, 4_000][Int(seed % 3)]
        for read in 0..<8 {
            let times = (0..<Int.random(in: 0...180, using: &random)).map { _ in
                Self.now.addingTimeInterval(Double(Int.random(in: -span * 4...0, using: &random)) / 4)
            }
            if Bool.random(using: &random) {
                let records = times.sorted().enumerated().map { index, time in
                    let denied = Int.random(in: 0..<3, using: &random) == 0
                    return DecisionRecord(
                        time: time, verdict: denied ? .denied : .allowed, host: .hook(.claude), tool: .bash,
                        command: "c\(read).\(index)", rule: denied ? Self.rules.randomElement(using: &random) : nil)
                }
                state.absorb(decisions: records, now: Self.now, calendar: Self.calendar)
                plain.absorb(decisions: records)
            } else {
                let events = times.map { time in
                    let denied = Bool.random(using: &random)
                    return AuditEvent(
                        time: time, kind: denied ? .commandDenied : .commandObserved, decision: denied ? .denied : .info,
                        subject: Self.rules.randomElement(using: &random) ?? "", agent: "claude", source: "audit.jsonl",
                        detail: Int.random(in: 0..<8, using: &random) == 0 ? ["path": "~/a"] : [:])
                }
                state.absorb(audit: events, now: Self.now, calendar: Self.calendar)
                plain.absorb(audit: events)
            }
            #expect(state.rows == plain.rows)
        }
    }

    /// 50,000 commands after an audit row that never finds its command: a
    /// search over every row per command takes minutes, past this suite's
    /// limit.
    @Test func aBusyWeekIsNotSearchedForEachCommand() {
        let count = 50_000
        let start = Self.now.addingTimeInterval(-Double(count))
        var state = TermState(now: Self.now, mode: .guarding, calendar: Self.calendar)
        state.absorb(audit: [AuditEvent(time: start.addingTimeInterval(-60), kind: .commandDenied, decision: .denied,
                                        subject: Self.rules[0], source: "audit.jsonl")],
                     now: Self.now, calendar: Self.calendar)
        state.absorb(decisions: (0..<count).map {
            DecisionRecord(time: start.addingTimeInterval(Double($0)), verdict: .allowed, host: .hook(.claude), tool: .bash, command: "c\($0)")
        }, now: Self.now, calendar: Self.calendar)
        #expect(state.rows.count == TermState.rowLimit)
        #expect(state.rows.last?.text == "c\(count - 1)")
        // Two seconds each side of a row, one row a second.
        let middle = state.rows[250]
        #expect(state.rowsNear(middle.time) == 248..<253)
        #expect(state.rowsNear(start) == 0..<0)
        #expect(state.rowsNear(Self.now.addingTimeInterval(60)) == 500..<500)
    }

    @Test func aFullStreamIsCountedWithoutRvsOwnChecks() {
        let own = DecisionRecord(time: Self.now, verdict: .allowed, host: .hook(.claude), tool: .bash, command: "echo rv-doctor-speed-check")
        let row = DecisionRecord(time: Self.now, verdict: .allowed, host: .hook(.claude), tool: .bash, command: "ls")
        let almost = Array(repeating: row, count: TermState.rowLimit - 1)
        #expect(TermState.fillsStream(almost + [own, own]) == false)
        #expect(TermState.fillsStream(almost + [own, row]))
    }
}
