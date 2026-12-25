import ArgumentParser
import Foundation
import Synchronization
import Testing
import RVDomain
import RVHistory
import RVIsolation
import RVTheme
@testable import RVCLI

/// `rv usage` (20 Dec 2026, mockup
/// https://claude.ai/artifact/Y5QAU7SWqyP4jXQeodhhnf, approved "as shown"):
/// today's spend per agent, and one daily line only the owner can loosen.
struct BudgetCommandTests {
    /// 10:00 UTC, Sun 20 Dec 2026.
    static let now = 1_797_760_800.0
    static let ink = Ink(colorOffPalette)
    static let owner = HostModeRequester(atTerminal: true, callingHosts: [])

    private final class Scratch {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-budget-\(UUID().uuidString)")
        var config: URL { root.appendingPathComponent("config") }
        init() throws { try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: root) }
    }

    private final class OwnerProbe: Sendable {
        private let asked = Mutex<[String]>([])
        let allow: Bool
        init(allow: Bool) { self.allow = allow }
        var summaries: [String] { asked.withLock { $0 } }
        func check(_ summary: String) async throws -> OwnerApproval {
            asked.withLock { $0.append(summary) }
            guard allow else { throw AllowOnceAuthError.required }
            return OwnerApproval.test
        }
    }

    static let samples: [SpendSample] = [
        // $4.00 input + $2.00 output at Opus 5.5 prices, on a plan.
        SpendSample(agent: "claude", project: "/Users/chris/CodingProjects/rv-app", source: "box1/a.jsonl", callID: "m1",
                    at: now - 600, model: "claude-opus-5-5", tokens: SpendTokens(input: 1_000_000, output: 100_000),
                    reportedCost: nil, payer: .plan),
        SpendSample(agent: "pi", project: "/Users/chris/site", source: "box2/b.jsonl", callID: "e1",
                    at: now - 300, model: "claude-sonnet-5-5", tokens: SpendTokens(input: 1000, output: 100),
                    reportedCost: .dollars(1, cents: 50), payer: .key),
        // Yesterday: in the week, not today.
        SpendSample(agent: "claude", project: "/Users/chris/CodingProjects/rv-app", source: "box0/a.jsonl", callID: "m0",
                    at: now - 86_400, model: "claude-opus-5-5", tokens: SpendTokens(input: 500_000),
                    reportedCost: nil, payer: .plan),
    ]

    private static func world(_ scratch: Scratch, samples: [SpendSample] = samples) -> BudgetRun.World {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return BudgetRun.World(
            samples: { samples }, budgetFile: SpendBudgetFile(configDirectory: scratch.config),
            calendar: SpendCalendar(calendar: calendar), now: { now })
    }

    @Test func registeredWithHelpTopic() {
        let names = RV.configuration.subcommands.map { $0.configuration.commandName }
        #expect(names.contains("usage"))
        #expect(HelpDispatch.topic(arguments: ["usage", "--help"]) == .usage)
    }

    @Test func plainWordsParse() {
        #expect(BudgetRun.parse([]) == .success(nil))
        #expect(BudgetRun.parse(["20", "a", "day"]) == .success(.daily(.dollars(20))))
        #expect(BudgetRun.parse(["20"]) == .success(.daily(.dollars(20))))
        #expect(BudgetRun.parse(["$20", "a", "day"]) == .success(.daily(.dollars(20))))
        #expect(BudgetRun.parse(["12.50", "per", "day"]) == .success(.daily(.dollars(12, cents: 50))))
        #expect(BudgetRun.parse(["+10", "today"]) == .success(.raise(.dollars(10))))
        #expect(BudgetRun.parse(["+$10"]) == .success(.raise(.dollars(10))))
        #expect(BudgetRun.parse(["off"]) == .success(.off))
        #expect(BudgetRun.parse(["twenty"]) == .failure(.words))
        #expect(BudgetRun.parse(["20", "a", "week"]) == .failure(.words))
        #expect(BudgetRun.parse(["off", "now"]) == .failure(.words))
    }

    /// `rv usage $20 a day` unquoted in zsh or bash arrives as `0 a day`.
    /// A new daily line is weighed against the saved line, not today's
    /// raised one: $25 over a $20 line raised by $10 makes today $35, so it asks.
    @Test func aNewLineUnderTodaysRaiseStillAsksWhenItLiftsToday() {
        let day = SpendDay(year: 2026, month: 12, day: 21)
        let raised = SpendBudget(daily: .dollars(20), raise: SpendRaise(day: day, amount: .dollars(10)))
        #expect(BudgetRun.needsOwner(.daily(.dollars(25)), current: raised, problem: nil))
        #expect(BudgetRun.needsOwner(.daily(.dollars(15)), current: raised, problem: nil) == false)
        #expect(BudgetRun.needsOwner(.daily(.dollars(25)), current: SpendBudget(daily: .dollars(20)), problem: nil))
        #expect(BudgetRun.needsOwner(.daily(.dollars(25)), current: .none, problem: nil) == false)
    }

    @Test func anAmountTheShellAteSaysTypeItWithoutDollar() {
        #expect(BudgetRun.parse(["0", "a", "day"]) == .failure(.zero))
        #expect(BudgetRun.parse(["+0", "today"]) == .failure(.zero))
        #expect(BudgetRun.parseMessage(.zero).contains("rv usage 20 a day"))
    }

    @Test func todayShowsEachAgentWithWhoPays() throws {
        let scratch = try Scratch()
        let out = BudgetRun.view(Self.world(scratch), ink: Self.ink, json: false, width: 100).stdout
        #expect(out.contains("◆ rv usage · Today · Sun 20 Dec · resets in 14h 0m"))
        #expect(out.contains("$7.50 today"))
        #expect(out.contains("rv-app"))
        #expect(out.contains("≈ $6.00  your Claude plan"))
        #expect(out.contains("$1.50  an API key"))
        #expect(out.contains("This week  $9.50 · busiest Sun, $7.50"))
        #expect(out.contains("≈ is the same work at API prices"))
        #expect(out.contains("rv usage 20 a day"))
    }

    @Test func nothingCountedSaysSo() throws {
        let scratch = try Scratch()
        let out = BudgetRun.view(Self.world(scratch, samples: []), ink: Self.ink, json: false).stdout
        #expect(out.contains("$0 today"))
        #expect(out.contains("Nothing counted yet today"))
    }

    @Test func aFirstLineNeedsNoOwnerAndSaysWhatHappens() async throws {
        let scratch = try Scratch()
        let probe = OwnerProbe(allow: false)
        let world = Self.world(scratch)
        let out = await BudgetRun.change(.daily(.dollars(20)), world: world, requester: .unattended, ink: Self.ink,
                                         json: false, authenticate: probe.check)
        #expect(out.exitCode == 0)
        #expect(probe.summaries.isEmpty)
        #expect(out.stdout.contains("At $16  rv tells you"))
        #expect(out.stdout.contains("At $20  new commands, edits and prompts stop"))
        #expect(world.budgetFile.load().budget.daily == .dollars(20))
        // Lower only adds stops: still no owner check.
        _ = await BudgetRun.change(.daily(.dollars(10)), world: world, requester: .unattended, ink: Self.ink,
                                   json: false, authenticate: probe.check)
        #expect(probe.summaries.isEmpty)
        #expect(world.budgetFile.load().budget.daily == .dollars(10))
    }

    @Test func raisingAsksTheOwnerAndARefusalChangesNothing() async throws {
        let scratch = try Scratch()
        let world = Self.world(scratch)
        #expect(world.budgetFile.save(SpendBudget(daily: .dollars(5))))
        let no = OwnerProbe(allow: false)
        for change in [BudgetRun.Change.raise(.dollars(10)), .daily(.dollars(30)), .off] {
            let out = await BudgetRun.change(change, world: world, requester: Self.owner, ink: Self.ink,
                                             json: false, authenticate: no.check)
            #expect(out.exitCode != 0)
            #expect(world.budgetFile.load().budget == SpendBudget(daily: .dollars(5)))
        }
        #expect(no.summaries == ["raise today's budget by $10", "raise your daily budget to $30", "turn your budget off"])
        // Not at the owner's terminal: never asks.
        let never = OwnerProbe(allow: true)
        let agent = await BudgetRun.change(.raise(.dollars(10)), world: world, requester: .unattended, ink: Self.ink,
                                           json: false, authenticate: never.check)
        #expect(agent.exitCode != 0)
        #expect(never.summaries.isEmpty)
        // The owner says yes: today's line is $15, back to $5 tomorrow.
        let yes = OwnerProbe(allow: true)
        let raised = await BudgetRun.change(.raise(.dollars(10)), world: world, requester: Self.owner, ink: Self.ink,
                                            json: false, authenticate: yes.check)
        #expect(raised.exitCode == 0)
        #expect(raised.stdout.contains("Today's line is $15"))
        let budget = world.budgetFile.load().budget
        #expect(budget.limit(on: SpendDay(year: 2026, month: 12, day: 20)) == .dollars(15))
        #expect(budget.limit(on: SpendDay(year: 2026, month: 12, day: 21)) == .dollars(5))
    }

    /// Today's raise ends at midnight, a daily line does not: a line above
    /// the old one is the owner's, however high today's raise reaches.
    @Test func aHigherLineUnderTodaysRaiseStillAsksTheOwner() async throws {
        let scratch = try Scratch()
        let world = Self.world(scratch)
        let raised = SpendBudget(
            daily: .dollars(20), raise: SpendRaise(day: SpendDay(year: 2026, month: 12, day: 20), amount: .dollars(30)))
        #expect(world.budgetFile.save(raised))
        let no = OwnerProbe(allow: false)
        let out = await BudgetRun.change(.daily(.dollars(45)), world: world, requester: Self.owner, ink: Self.ink,
                                         json: false, authenticate: no.check)
        #expect(out.exitCode != 0)
        #expect(no.summaries == ["raise your daily budget to $45"])
        #expect(world.budgetFile.load().budget == raised)
    }

    /// The new line is what stops from tomorrow; today's raise still counts.
    @Test func aLowerLineUnderTodaysRaiseSaysWhereTodayStops() async throws {
        let scratch = try Scratch()
        let world = Self.world(scratch)
        #expect(world.budgetFile.save(SpendBudget(
            daily: .dollars(20), raise: SpendRaise(day: SpendDay(year: 2026, month: 12, day: 20), amount: .dollars(30)))))
        let out = await BudgetRun.change(.daily(.dollars(10)), world: world, requester: .unattended, ink: Self.ink,
                                         json: false, authenticate: OwnerProbe(allow: false).check)
        #expect(out.exitCode == 0)
        #expect(out.stdout.contains("At $40  new commands, edits and prompts stop"), "\(out.stdout)")
        #expect(out.stdout.contains("Today's raise ends at midnight. Then $10 a day."), "\(out.stdout)")
    }

    /// Every budget change is in the audit log, with who approved it.
    @Test func budgetChangesAreAudited() async throws {
        let scratch = try Scratch()
        let world = Self.world(scratch)
        #expect(world.budgetFile.save(SpendBudget(daily: .dollars(5))))
        for change in [BudgetRun.Change.raise(.dollars(10)), .daily(.dollars(30)), .daily(.dollars(3)), .off] {
            let out = await BudgetRun.change(change, world: world, requester: Self.owner, ink: Self.ink,
                                             json: false, authenticate: OwnerProbe(allow: true).check)
            #expect(out.exitCode == 0)
        }
        let events = AuditLedger(configDirectory: scratch.config).events().filter { $0.subject == "budget" }
        #expect(events.map { $0.detail["direction"] } == ["loosening", "loosening", "tightening", "loosening"])
        #expect(events.map { $0.detail["authorized_by"] }
            == [OwnerConfirmation.testAuthorization, OwnerConfirmation.testAuthorization, "none", OwnerConfirmation.testAuthorization])
        #expect(events.map { $0.detail["new"] } == [
            "$5 a day, raised by $10 on 2026-12-20", "$30 a day, raised by $10 on 2026-12-20",
            "$3 a day, raised by $10 on 2026-12-20", "off",
        ])
    }

    @Test func aTeamBudgetDoesNotChangeHere() async throws {
        let scratch = try Scratch()
        let world = Self.world(scratch)
        #expect(world.budgetFile.save(SpendBudget(daily: .dollars(20), setByTeam: true)))
        let out = await BudgetRun.change(.daily(.dollars(5)), world: world, requester: Self.owner, ink: Self.ink,
                                         json: false, authenticate: OwnerProbe(allow: true).check)
        #expect(out.exitCode != 0)
        #expect(out.stderr.contains("Your team sets this budget"))
        #expect(world.budgetFile.load().budget.daily == .dollars(20))
    }

    @Test func spentPastTheLineOffersTheOwnersRaise() throws {
        let scratch = try Scratch()
        let world = Self.world(scratch)
        #expect(world.budgetFile.save(SpendBudget(daily: .dollars(5))))
        let out = BudgetRun.view(world, ink: Self.ink, json: false).stdout
        #expect(out.contains("stopped"))
        #expect(out.contains("$7.50 of $5"))
        #expect(out.contains("rv usage +10 today · you, with Touch ID"))
    }

    @Test func jsonCarriesTheSameNumbers() throws {
        let scratch = try Scratch()
        let world = Self.world(scratch)
        #expect(world.budgetFile.save(SpendBudget(daily: .dollars(20))))
        let out = BudgetRun.view(world, ink: Self.ink, json: true).stdout
        #expect(out.contains(#""schema":"rv.budget.v1""#))
        #expect(out.contains(#""spent":7.5"#))
        #expect(out.contains(#""limit":20"#))
        #expect(out.contains(#""state":"under""#))
    }
}

extension BudgetCommandTests {
    @Test func theWeekShowsEachDayAndWhoCostMost() throws {
        let scratch = try Scratch()
        let world = Self.world(scratch)
        #expect(world.budgetFile.save(SpendBudget(daily: .dollars(2))))
        let out = BudgetRun.weekText(BudgetRun.read(world), ink: Self.ink, width: 90)
        #expect(out.contains("14 Dec–20 Dec"))
        #expect(out.contains("$9.50"))
        #expect(out.contains("3 runs"))
        #expect(out.contains("Sat"))
        #expect(out.contains("$2.00 ✕ hit the $2 line"))
        #expect(out.contains("$7.50 so far"))
        #expect(out.contains("claude ≈ $8.00 · pi $1.50"))
        #expect(BudgetRun.weekText(BudgetRun.read(Self.world(scratch, samples: [])), ink: Self.ink).isEmpty)
    }

    @Test func aRunCostsWhatItsBoxCounted() {
        let rvApp = "/Users/chris/CodingProjects/rv-app"
        #expect(BudgetRun.runSpend(samples: Self.samples, project: rvApp, agent: "claude",
                                   from: Self.now - 3600, to: Self.now) == "≈ $6.00")
        #expect(BudgetRun.runSpend(samples: Self.samples, project: "/elsewhere", agent: "claude",
                                   from: Self.now - 3600, to: Self.now) == nil)
    }

    @Test func bareRvSpentRow() {
        let spend = SpendToday(day: SpendDay(year: 2026, month: 12, day: 20), total: SpendTotal(), budget: .none,
                               verdict: .noBudget, budgetProblem: nil)
        #expect(BudgetRun.statusSpent(spend) == nil)
    }

    /// With no line there is nothing to raise: the owner is not asked for a
    /// change that would do nothing.
    @Test func aRaiseWithNoLineIsRefusedBeforeTheOwner() async throws {
        let scratch = try Scratch()
        let world = Self.world(scratch)
        let probe = OwnerProbe(allow: true)
        let out = await BudgetRun.change(.raise(.dollars(10)), world: world, requester: Self.owner, ink: Self.ink,
                                         json: false, authenticate: probe.check)
        #expect(out.exitCode == EX_USAGE)
        #expect(out.stderr.contains("There is no daily budget to raise"))
        #expect(out.stderr.contains("rv usage 20 a day"))
        #expect(probe.summaries.isEmpty)
        #expect(world.budgetFile.load().budget.raise == nil)
    }
}
