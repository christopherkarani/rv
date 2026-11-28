import Foundation
import RVDomain
@testable import RVHistory
import Testing

/// C6's hard gate: no offer while the judge is in shadow or the owner is
/// not at a terminal; an offer, with the week's receipts, otherwise.
@Suite("Start guarding gate")
struct StartGuardingGateTests {
    /// Saturday 2026-11-28 15:00 UTC.
    static let now = Date(timeIntervalSince1970: 1_795_878_000)

    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// A watched week: a row before the window, two push --force would-stops,
    /// one rm would-stop.
    static var week: WeekTally {
        func row(_ at: TimeInterval, wouldBe: String? = nil) -> DecisionRecord {
            DecisionRecord(
                time: now.addingTimeInterval(-at), verdict: .allowed, host: .hook(.claude), tool: .bash,
                command: "x", wouldBe: wouldBe.map { DecisionWouldBe(verdict: .denied, rule: $0) })
        }
        let rows = [
            row(8 * 86_400), row(3_600, wouldBe: "core.git:push-force"), row(7_200, wouldBe: "core.git:push-force"),
            row(9_000, wouldBe: "core.filesystem:rm-rf-parent"), row(60),
        ]
        return WeekTally(decisions: rows, audit: [], now: now, calendar: utc)
    }

    static func verdict(
        judge: JudgeMode? = .live, owner: Bool = true, pinned: Bool = false, paused: Bool = false,
        watching: [HookHost] = [.codex, .claude], week: WeekTally = week
    ) -> StartGuardingGate.Verdict {
        StartGuardingGate.evaluate(
            judgeMode: judge, ownerAtTerminal: owner, organizationPinsEnforce: pinned, paused: paused,
            watching: watching, week: week, unlocked: 1)
    }

    @Test("closed while the judge is in shadow, whatever else is true")
    func shadowCloses() {
        #expect(Self.verdict(judge: nil) == .closed(.judgeInShadow))
        #expect(Self.verdict(judge: .shadow) == .closed(.judgeInShadow))
        #expect(StartGuardingGate.precheck(judgeMode: nil, ownerAtTerminal: true) == .judgeInShadow)
        #expect(StartGuardingGate.precheck(judgeMode: .shadow, ownerAtTerminal: true) == .judgeInShadow)
    }

    @Test("closed when the owner check fails: no terminal, a pipe, an agent")
    func ownerCloses() {
        #expect(Self.verdict(owner: false) == .closed(.notOwnerAtTerminal))
        #expect(StartGuardingGate.precheck(judgeMode: .live, ownerAtTerminal: false) == .notOwnerAtTerminal)
    }

    @Test("closed with nothing to guard, a pause, an organization pin, or less than a week")
    func otherCloses() {
        #expect(Self.verdict(pinned: true) == .closed(.organizationPins))
        #expect(Self.verdict(paused: true) == .closed(.paused))
        #expect(Self.verdict(watching: []) == .closed(.nothingWatched))
        let young = WeekTally(decisions: [], audit: [], now: Self.now, calendar: Self.utc)
        #expect(Self.verdict(week: young) == .closed(.notAWeekYet))
        let noLog = WeekTally(decisions: nil, audit: [], now: Self.now, calendar: Self.utc)
        #expect(Self.verdict(week: noLog) == .closed(.notAWeekYet))
    }

    @Test("open: the live judge, the owner at a terminal, a watched week")
    func opens() throws {
        #expect(StartGuardingGate.precheck(judgeMode: .live, ownerAtTerminal: true) == nil)
        guard case .offer(let offer) = Self.verdict() else {
            Issue.record("expected an offer")
            return
        }
        // Setup order, not the order the caller listed them.
        #expect(offer.agents == [.claude, .codex])
        #expect(offer.days == 7)
        #expect(offer.commandsChecked == 4)
        #expect(offer.wouldStop == 3)
        #expect(offer.wouldStopByPack == [.init(pack: "core.git", count: 2), .init(pack: "core.filesystem", count: 1)])
        #expect(offer.unlocked == 1)
    }

    @Test("unlocks count only rv unlock overrides in the window")
    func unlocks() {
        func event(_ override: String, _ ago: TimeInterval, kind: AuditEventKind = .commandOverride) -> AuditEvent {
            AuditEvent(time: Self.now.addingTimeInterval(-ago), kind: kind, decision: .allowed,
                       subject: "core.git:push-force", source: "audit.jsonl", detail: ["override": override])
        }
        let audit = [
            event("allowOnce", 60), event("allowOnce", 120), event("allowlist", 60),
            event("allowOnce", 9 * 86_400), event("allowOnce", 60, kind: .commandDenied),
        ]
        #expect(StartGuardingGate.unlocks(in: audit, since: Self.now.addingTimeInterval(-7 * 86_400)) == 2)
    }
}
