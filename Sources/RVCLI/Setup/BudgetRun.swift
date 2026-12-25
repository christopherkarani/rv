#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVHistory
import RVIsolation
import RVPolicy
import RVPresentation
import RVTerm
import RVTheme

/// `rv usage` (Chris approved the 17 choices "as shown", 20 Dec 2026;
/// mockup https://claude.ai/artifact/Y5QAU7SWqyP4jXQeodhhnf): today's spend
/// across every agent rv can count, and one daily line.
///
/// Amounts are typed without `$` (`rv usage 20 a day`, `rv usage +10
/// today`): zsh and bash read `$20` as `$2` then `0`, so the amount would
/// never arrive. A `$` that does arrive (quoted) still parses.
///
/// Who may change it: an agent's `rv usage <change>` is stopped by
/// self-protection before it gets here. Here, lowering or setting a first
/// line only adds stops, so it needs no owner check; a raise, a higher line
/// or `off` takes Touch ID or the password at a terminal.
enum BudgetRun {
    enum Change: Equatable {
        case daily(SpendMoney)
        case raise(SpendMoney)
        case off
    }

    /// What `rv usage` reads and writes; live in `World.live`, fakes in tests.
    struct World {
        var samples: @Sendable () -> [SpendSample]
        var budgetFile: SpendBudgetFile
        var calendar = SpendCalendar()
        var now: @Sendable () -> Double = { Date().timeIntervalSince1970 }

        static func live(home: HomeDirectory) -> World {
            let mirror = SpendMirror(home: home.path)
            return World(
                samples: { mirror.samples() },
                budgetFile: SpendBudgetFile(configDirectory: RVPolicyPaths.configDirectory(home: home)))
        }
    }

    static let viewCommand = "rv usage"
    static let raiseCommand = "rv usage +10 today"
    static let offCommand = "rv usage off"
    static let weekCommand = "rv log week"

    // MARK: Words

    /// `[]` is the view; otherwise the change the words ask for.
    static func parse(_ words: [String]) -> Result<Change?, ParseFailure> {
        guard let first = words.first else { return .success(nil) }
        if first == "off" {
            return words.count == 1 ? .success(.off) : .failure(.words)
        }
        let rest = Array(words.dropFirst())
        let raising = first.hasPrefix("+")
        let amountText = raising ? String(first.dropFirst()) : first
        guard let amount = SpendMoney(parsing: amountText) else { return .failure(.words) }
        guard amount.micros > 0 else { return .failure(.zero) }
        if raising {
            return rest.isEmpty || rest == ["today"] ? .success(.raise(amount)) : .failure(.words)
        }
        let daily: [[String]] = [[], ["a", "day"], ["per", "day"], ["/day"], ["daily"]]
        return daily.contains(rest) ? .success(.daily(amount)) : .failure(.words)
    }

    enum ParseFailure: Error, Equatable {
        case words
        /// `$20` unquoted arrives as `0`: the shell ate `$2`.
        case zero
    }

    static func parseMessage(_ failure: ParseFailure) -> String {
        switch failure {
        case .words:
            CLIErrorLine.text(
                "rv usage wants an amount", label: "Like:", commands: ["rv usage 20 a day", "rv usage +10 today", offCommand])
        case .zero:
            CLIErrorLine.text(
                "rv usage needs an amount above 0", label: "Type it without $:", commands: ["rv usage 20 a day"],
                detail: ["your shell reads $20 as $2, then 0"])
        }
    }

    // MARK: Reading

    struct Today {
        var spend: SpendToday
        /// Oldest first, today last.
        var week: [(day: SpendDay, total: SpendTotal)]
        var secondsToReset: Double
    }

    static func read(_ world: World) -> Today {
        let now = world.now()
        let ledger = SpendLedger(samples: world.samples())
        let days = world.calendar.days(endingAt: now, count: 7)
        let totals = ledger.totals(on: days, day: world.calendar.day)
        let today = world.calendar.day(now)
        let total = totals.last ?? SpendTotal()
        let (budget, problem) = world.budgetFile.load()
        let spend = SpendToday(
            day: today, total: total, budget: budget,
            verdict: budget.verdict(spent: total.money, on: today), budgetProblem: problem)
        return Today(spend: spend, week: Array(zip(days, totals)).map { ($0.0, $0.1) },
                     secondsToReset: world.calendar.secondsToReset(from: now))
    }

    // MARK: View

    static func view(_ world: World, ink: Ink, json: Bool, width: Int = 80) -> SetupOutcome {
        let today = read(world)
        if json { return document(Document(today)) }
        return SetupOutcome(stdout: screen(today, ink: ink, width: width).render(ink, width: width), exitCode: 0)
    }

    static func screen(_ today: Today, ink: Ink, width: Int) -> Screen {
        let spend = today.spend
        let total = spend.total
        let resets = "resets in " + countdown(today.secondsToReset)
        var screen = Screen([.header("usage", pill: pill(spend.verdict), note: dayLabel(spend.day), right: resets), .gap])
        screen.blocks.append(.raw("  " + spentLine(spend, ink: ink, meterWidth: 24)))
        if let problem = spend.budgetProblem {
            screen.blocks += [.gap, .card(.warn, ["rv can't trust budget.json, so nothing stops on it: \(problem)"])]
        }
        if total.rows.isEmpty {
            screen.blocks += [.gap, .text("Nothing counted yet today. rv counts what agents in the box use.")]
        } else {
            screen.blocks += [.gap, .rows(agentRows(total))]
        }
        if total.unpricedCalls > 0 {
            screen.blocks.append(.note("\(total.unpricedCalls) model \(total.unpricedCalls == 1 ? "call" : "calls") not counted: rv has no price for that model"))
        }
        let weekMoney = today.week.reduce(SpendMoney.zero) { $0 + $1.total.money }
        if weekMoney.micros > 0 {
            let approx = today.week.allSatisfy { $0.total.key.micros == 0 } ? "≈ " : ""
            var week = "This week  " + approx + weekMoney.display
            if let busiest = today.week.max(by: { $0.total.money < $1.total.money }), busiest.total.money.micros > 0 {
                week += " · busiest \(weekday(busiest.day)), \(approx)\(busiest.total.money.display)"
            }
            screen.blocks += [.gap, .raw("  " + ink.detail(week))]
        }
        if total.plan.micros > 0 {
            screen.blocks.append(.raw("  " + ink.detail("≈ is the same work at API prices. Plans aren't charged per token.")))
        }
        screen.blocks.append(.gap)
        if spend.budget.setByTeam {
            screen.blocks.append(.note("Set by your team. Ask an admin to raise it in the console."))
        } else if spend.budget.daily == nil {
            screen.blocks.append(.next("Draw a line", command: "rv usage 20 a day"))
        } else if spend.verdict.stops {
            screen.blocks.append(.next("Raise it once", command: raiseCommand, owner: true))
        } else {
            screen.blocks.append(.next("Change it", command: "rv usage \(suggested(spend.budget)) a day"))
        }
        screen.blocks.append(.next("By day", command: weekCommand))
        return screen
    }

    /// `$12.40 of $20  ▇▇▇▇░░░  62% · ≈ 3.1M tokens`, or `$12.40 today · ≈ …`
    /// with no budget. Shared with bare `rv`'s Spent row.
    static func spentLine(_ spend: SpendToday, ink: Ink, meterWidth: Int) -> String {
        let total = spend.total
        let approx = total.isEstimate ? "≈ " : ""
        let tokens = total.tokens > 0 ? " · " + approx + spendTokensDisplay(total.tokens) : ""
        guard let limit = spend.budget.limit(on: spend.day) else {
            return ink.name(approx + total.money.display) + ink.detail(" today" + tokens)
        }
        let percent = total.money.percent(of: limit) ?? 0
        let tone: Tone = switch spend.verdict {
        case .spent: .bad
        case .warned: .warn
        case .noBudget, .under: .name
        }
        let meter = ink.meter(Double(percent) / 100, width: meterWidth)
        return ink.paint(approx + total.money.display, tone) + " of " + limit.displayShort
            + (meter.isEmpty ? "" : "  " + meter) + "  " + ink.detail("\(percent)%" + tokens)
    }

    /// Bare `rv`'s Spent row: nil when nothing was counted and no line is set.
    static func statusSpent(_ spend: SpendToday) -> StatusSpent? {
        let total = spend.total
        let limit = spend.budget.limit(on: spend.day)
        guard total.money.micros > 0 || total.tokens > 0 || limit != nil else { return nil }
        let approx = total.isEstimate ? "≈ " : ""
        let line: StatusSpent.Line = switch spend.verdict {
        case .noBudget: .none
        case .under: .under
        case .warned: .warned
        case .spent: .spent
        }
        return StatusSpent(
            money: approx + total.money.display, limit: limit?.displayShort,
            percent: limit.flatMap { total.money.percent(of: $0) },
            tokens: total.tokens > 0 ? approx + spendTokensDisplay(total.tokens) : nil, line: line)
    }

    /// One run's cost for the box receipt: `≈ $0.42` on a plan sign-in,
    /// `$0.42` from a key, nil when rv counted nothing for it.
    static func runSpend(samples: [SpendSample], project: String, agent: String?, from: Double, to: Double) -> String? {
        let picked = SpendLedger(samples: samples.filter {
            $0.project == project && (agent == nil || $0.agent == agent) && $0.at >= from - 5 && $0.at <= to + 5
        }).samples
        guard picked.isEmpty == false else { return nil }
        var money = SpendMoney.zero
        for sample in picked { money += sample.cost() ?? .zero }
        guard money.micros > 0 else { return nil }
        let plan = picked.contains { $0.payer == .plan }
        let key = picked.contains { $0.payer == .key }
        return (plan && key == false ? "≈ " : "") + money.display
    }

    /// rv term's spend: today's sum and line, and each run's cost. Nil
    /// when nothing was counted today and no line is set.
    static func termSpend(
        samples: [SpendSample], budgetFile: SpendBudgetFile, runs: [TermRunFacts], calendar: SpendCalendar = SpendCalendar(),
        now: Double
    ) -> TermSpend? {
        let day = calendar.day(now)
        let total = SpendLedger(samples: samples).total(on: day, day: calendar.day)
        let budget = budgetFile.load().budget
        let limit = budget.limit(on: day)
        guard total.money.micros > 0 || limit != nil else { return nil }
        let line: TermSpend.Line = switch budget.verdict(spent: total.money, on: day) {
        case .noBudget: .none
        case .under: .under
        case .warned: .warned
        case .spent: .spent
        }
        var perRun: [String: String] = [:]
        for run in runs {
            perRun[run.id] = runSpend(
                samples: samples, project: run.project, agent: run.agent,
                from: run.started.timeIntervalSince1970, to: (run.ended?.timeIntervalSince1970 ?? now))
        }
        return TermSpend(
            money: (total.isEstimate ? "≈ " : "") + total.money.display, limit: limit?.displayShort,
            percent: limit.flatMap { total.money.percent(of: $0) }, line: line, runs: perRun)
    }

    static func agentRows(_ total: SpendTotal) -> [Screen.Row] {
        let rows = total.rows
        let projectWidth = min(14, rows.map { folder($0.project).count }.max() ?? 0)
        let moneyWidth = rows.map(\.moneyDisplay.count).max() ?? 0
        return rows.map { row in
            let runs = row.sources.count
            return Screen.Row(row.agent, [
                Screen.Span(pad(folder(row.project), projectWidth) + "  ", .detail),
                Screen.Span(pad("\(runs) \(runs == 1 ? "run" : "runs")", 6) + "  ", .detail),
                Screen.Span(pad(spendTokensDisplay(row.tokens), 12) + "  "),
                Screen.Span(String(repeating: " ", count: moneyWidth - row.moneyDisplay.count) + row.moneyDisplay, .name),
                Screen.Span("  " + payer(row), .detail),
            ])
        }
    }

    /// Who pays: a plan sign-in (≈) or a key.
    static func payer(_ row: SpendRow) -> String {
        if row.planMoney, row.keyMoney { return "plan and key" }
        guard row.planMoney else { return "an API key" }
        switch row.agent {
        case "claude": return "your Claude plan"
        case "codex": return "your ChatGPT plan"
        default: return "your plan"
        }
    }

    // MARK: Week

    /// `rv log week`'s spend: one bar per day against the line, then the
    /// agents that cost most. Empty when nothing was counted all week.
    static func weekText(_ today: Today, ink: Ink, width: Int = 80) -> String {
        let total = today.week.reduce(SpendMoney.zero) { $0 + $1.total.money }
        guard total.micros > 0 else { return "" }
        let tokens = today.week.reduce(Int64(0)) { $0 + $1.total.tokens }
        let runs = Set(today.week.flatMap { $0.total.rows.flatMap(\.sources) }).count
        let estimate = today.week.allSatisfy { $0.total.key.micros == 0 }
        let approx = estimate ? "≈ " : ""
        let first = today.week.first?.day, last = today.week.last?.day
        let span = first.map { "\($0.day) \(monthName($0.month))" } ?? ""
        let right = "\(approx)\(total.display) · \(approx)\(spendTokensDisplay(tokens)) · \(runs) \(runs == 1 ? "run" : "runs")"
        var screen = Screen([.header("usage", note: span + (last.map { "–\($0.day) \(monthName($0.month))" } ?? ""), right: right), .gap])
        let line = today.spend.budget.daily
        let top = max(line?.micros ?? 0, today.week.map(\.total.money.micros).max() ?? 0)
        let barWidth = max(10, min(40, width - 36))
        for (index, entry) in today.week.enumerated() {
            let money = entry.total.money
            let isToday = index == today.week.count - 1
            var text = "  " + ink.detail(weekday(entry.day)) + "   "
            if money.micros == 0 {
                // Colour off there are no bars, so the words sit right beside the day.
                let gap = ink.meter(1, width: 1).isEmpty ? 1 : barWidth + 1
                text += ink.detail("·" + String(repeating: " ", count: gap) + (isToday ? "nothing yet" : "no runs"))
            } else {
                let meter = ink.meter(top > 0 ? Double(money.micros) / Double(top) : 0, width: barWidth)
                text += (meter.isEmpty ? "" : meter + "  ") + ink.name(approx + money.display)
                if isToday { text += ink.detail(" so far") }
                if let line, money >= line, isToday == false {
                    text += " " + ink.mark(.stopped) + ink.detail(" hit the \(line.displayShort) line")
                }
            }
            screen.blocks.append(.raw(text))
        }
        var agents: [String: (SpendMoney, Bool)] = [:]
        for entry in today.week {
            for row in entry.total.rows {
                let previous = agents[row.agent] ?? (.zero, true)
                agents[row.agent] = (previous.0 + row.money, previous.1 && (row.keyMoney == false))
            }
        }
        let byAgent = agents.sorted { ($0.value.0, $1.key) > ($1.value.0, $0.key) }
            .map { "\($0.key) " + ($0.value.1 ? "≈ " : "") + $0.value.0.display }
        if byAgent.isEmpty == false {
            screen.blocks += [.gap, .rows([Screen.Row("By agent", byAgent.joined(separator: " · "))])]
        }
        if estimate {
            screen.blocks.append(.raw("  " + ink.detail("≈ is the same work at API prices. Plans aren't charged per token.")))
        }
        screen.blocks += [.gap, .next("Today, by agent", command: viewCommand)]
        return screen.render(ink, width: width)
    }

    // MARK: Change

    static func change(
        _ change: Change, world: World, requester: HostModeRequester, ink: Ink, json: Bool,
        authenticate: (String) async throws -> OwnerApproval
    ) async -> SetupOutcome {
        let today = world.calendar.day(world.now())
        let (current, problem) = world.budgetFile.load()
        if current.setByTeam {
            return failure(CLIErrorLine.text(
                "your team sets this budget in the console, so it can't change here",
                detail: ["ask an admin to raise it in the console"]), EX_NOPERM)
        }
        // A raise lifts a line; with none it would be saved and do nothing.
        if case .raise = change, current.daily == nil {
            return failure(CLIErrorLine.text(
                problem == nil ? "there is no daily budget to raise" : "rv can't read budget.json, so there is no daily budget to raise",
                label: "Set one first:", commands: ["rv usage 20 a day"]), EX_USAGE)
        }
        let updated = applied(change, to: current, on: today)
        let loosens = needsOwner(change, current: current, problem: problem)
        var authority = ChangeAuthority.notAsked
        if loosens {
            guard requester.atTerminal else {
                return failure(notAtTerminal(requester, command: words(change), ink: ink), EX_NOPERM)
            }
            do {
                authority = .owner(try await authenticate(summary(change)))
            } catch {
                return failure(CLIErrorLine.text("the budget didn't change: \(summary(change)) needs the device owner"), EX_NOPERM)
            }
        }
        do {
            let event = ConfigChangeAudit.setting(
                auditName, from: problem == nil ? auditWords(current) : "unreadable", to: auditWords(updated),
                direction: loosens ? .loosening : .tightening, time: Date(timeIntervalSince1970: world.now()))
            try ConfigChangeAudit.commit(
                event, by: authority, configDirectory: world.budgetFile.url.deletingLastPathComponent()
            ) {
                guard world.budgetFile.save(updated) else { throw BudgetUnwritable() }
            }
        } catch let unrecorded as ConfigChangeUnrecorded {
            return failure(ConfigChangeRefusal.message(command: viewCommand, unrecorded), ConfigChangeRefusal.exitCode(unrecorded.reason))
        } catch {
            return failure(CLIErrorLine.text("rv could not write budget.json, so the budget didn't change"), EX_CANTCREAT)
        }
        let after = read(world)
        if json { return document(Document(after)) }
        return SetupOutcome(stdout: changed(change, after, ink: ink), exitCode: 0)
    }

    private struct BudgetUnwritable: Error {}

    /// The setting's name in the audit log.
    static let auditName = "budget"

    /// `$20 a day, raised by $10 on 2026-12-20`, `off`: the audit log's
    /// prior and new values.
    static func auditWords(_ budget: SpendBudget) -> String {
        guard let daily = budget.daily else { return "off" }
        let raise = budget.raise.map { ", raised by \($0.amount.displayShort) on \($0.day.key)" } ?? ""
        return "\(daily.displayShort) a day" + raise
    }

    static func applied(_ change: Change, to budget: SpendBudget, on day: SpendDay) -> SpendBudget {
        var budget = budget
        switch change {
        case .daily(let amount):
            budget.daily = amount
        case .raise(let amount):
            let earlier = budget.raise?.day == day ? budget.raise?.amount ?? .zero : .zero
            budget.raise = SpendRaise(day: day, amount: earlier + amount)
        case .off:
            budget.daily = nil
            budget.raise = nil
        }
        return budget
    }

    /// Only a change that can let more run asks for the owner: a raise, a
    /// higher line, or off. A first line or a lower one only adds stops.
    /// Higher is against the saved line, not today's raised one: the raise
    /// ends at midnight and the new line does not.
    static func needsOwner(_ change: Change, current: SpendBudget, problem: String?) -> Bool {
        if problem != nil { return true }
        switch change {
        case .raise: return true
        case .off: return current.daily != nil
        case .daily(let amount):
            guard let line = current.daily else { return false }
            return amount > line
        }
    }

    static func changed(_ change: Change, _ after: Today, ink: Ink) -> String {
        let spend = after.spend
        var lines: [String] = []
        switch change {
        case .off:
            lines.append(ink.doneLine("Budget off. rv keeps counting, and stops nothing for spend."))
            lines += ["", "  " + ink.hint("Draw a line again:", command: "rv usage 20 a day")]
            return lines.joined(separator: "\n") + "\n"
        case .raise(let amount):
            let line = spend.budget.limit(on: spend.day) ?? amount
            lines.append(ink.doneLine("Raised by \(amount.displayShort) for today. Today's line is \(line.displayShort)."))
            lines.append("  " + ink.detail("Back to \(spend.budget.daily?.displayShort ?? line.displayShort) at midnight."))
        case .daily(let amount):
            // Today's raise, if any, still counts until midnight.
            let today = spend.budget.limit(on: spend.day) ?? amount
            let warnAt = SpendMoney(micros: today.micros / 100 * Int64(spend.budget.warnPercent))
            let zone = TimeZone.current.abbreviation() ?? ""
            lines.append(ink.doneLine("Daily budget  \(ink.name(amount.displayShort)) for all your agents") + "  "
                + ink.detail("resets 00:00 \(zone)"))
            lines.append("  \(ink.mark(.done)) Counting       claude · codex · pi, in the box")
            lines.append("                   " + ink.detail("From each agent's own usage report"))
            lines.append("")
            lines.append("  \(ink.mark(.watching)) At \(warnAt.displayShort)  rv tells you, in rv term and the box's status line")
            lines.append("  \(ink.mark(.stopped)) At \(today.displayShort)  new commands, edits and prompts stop")
            lines.append("            " + ink.detail("Nothing running is killed. Nothing is lost."))
            if today != amount {
                lines.append("            " + ink.detail("Today's raise ends at midnight. Then \(amount.displayShort) a day."))
            }
        }
        lines.append("")
        lines.append("  " + ink.hint("See today:", command: viewCommand))
        lines.append("  " + ink.hint("Raise it once:", command: raiseCommand) + ink.detail(Screen.ownerTail))
        return lines.joined(separator: "\n") + "\n"
    }

    static func notAtTerminal(_ requester: HostModeRequester, command: String, ink: Ink) -> String {
        guard requester.hasTerminal else {
            return "\(ink.stopped) \(command) needs a terminal to ask for Touch ID or your password, and this has none.\n"
                + "\n  " + ink.detail("Run it yourself in a Terminal window:") + "\n    " + ink.command(command) + "\n"
        }
        let hosts = requester.callingHosts.map(\.agentName).sorted().joined(separator: ", ")
        return "\(ink.stopped) \(command) won't ask for Touch ID here: this shell was started by \(hosts.isEmpty ? "an agent" : hosts).\n"
            + "\n  " + ink.detail("Open a new Terminal window yourself and run:") + "\n    " + ink.command(command) + "\n"
    }

    static func words(_ change: Change) -> String {
        switch change {
        case .daily(let amount): "rv usage \(bare(amount)) a day"
        case .raise(let amount): "rv usage +\(bare(amount)) today"
        case .off: offCommand
        }
    }

    static func summary(_ change: Change) -> String {
        switch change {
        case .daily(let amount): "raise your daily budget to \(amount.displayShort)"
        case .raise(let amount): "raise today's budget by \(amount.displayShort)"
        case .off: "turn your budget off"
        }
    }

    // MARK: JSON

    struct Document: Encodable {
        let schema = "rv.budget.v1"
        let day: String
        let spent: Double
        let estimate: Bool
        let tokens: Int64
        let limit: Double?
        let state: String
        let setByTeam: Bool
        let notCounted: Int
        let agents: [Agent]
        let week: [Day]

        struct Agent: Encodable {
            let agent: String
            let folder: String?
            let runs: Int
            let tokens: Int64
            let spent: Double
            let estimate: Bool
        }

        struct Day: Encodable {
            let day: String
            let spent: Double
        }

        init(_ today: Today) {
            let spend = today.spend
            day = spend.day.key
            spent = dollars(spend.total.money)
            estimate = spend.total.isEstimate
            tokens = spend.total.tokens
            limit = spend.budget.limit(on: spend.day).map(dollars)
            state = switch spend.verdict {
            case .noBudget: "none"
            case .under: "under"
            case .warned: "warned"
            case .spent: "spent"
            }
            setByTeam = spend.budget.setByTeam
            notCounted = spend.total.unpricedCalls
            agents = spend.total.rows.map {
                Agent(agent: $0.agent, folder: $0.project.map(folder), runs: $0.sources.count, tokens: $0.tokens,
                      spent: dollars($0.money), estimate: $0.planMoney && $0.keyMoney == false)
            }
            week = today.week.map { Day(day: $0.day.key, spent: dollars($0.total.money)) }
        }
    }

    // MARK: Helpers

    static func pill(_ verdict: SpendBudgetVerdict) -> Verdict? {
        switch verdict {
        case .noBudget: nil
        case .under: .on
        case .warned: .watching
        case .spent: .stopped
        }
    }

    static func dollars(_ money: SpendMoney) -> Double { Double(money.micros) / 1_000_000 }

    /// `20` or `12.5`: an amount as typed back, no `$`.
    static func bare(_ money: SpendMoney) -> String {
        String(money.display.dropFirst()).replacingOccurrences(of: ",", with: "")
    }

    /// Half again the line, rounded to 5, as the "change it" example.
    static func suggested(_ budget: SpendBudget) -> String {
        guard let daily = budget.daily else { return "20" }
        let dollars = Int((Double(daily.micros) / 1_000_000 * 1.5 / 5).rounded()) * 5
        return String(max(5, dollars))
    }

    static func folder(_ project: String?) -> String {
        guard let project, project.isEmpty == false else { return "" }
        return URL(fileURLWithPath: project).lastPathComponent
    }

    static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
    }

    static func countdown(_ seconds: Double) -> String {
        let minutes = max(0, Int(seconds / 60))
        return minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    }

    static func dayLabel(_ day: SpendDay) -> String {
        "Today · \(weekday(day)) \(day.day) \(monthName(day.month))"
    }

    static func weekday(_ day: SpendDay) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        guard let date = calendar.date(from: DateComponents(year: day.year, month: day.month, day: day.day)) else { return "" }
        return ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"][calendar.component(.weekday, from: date) - 1]
    }

    static func monthName(_ month: Int) -> String {
        let names = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        return (1...12).contains(month) ? names[month - 1] : ""
    }

    private static func document(_ document: Document) -> SetupOutcome {
        SetupOutcome(stdout: ((try? RobotJSON.encode(document)) ?? "") + "\n", exitCode: 0)
    }

    private static func failure(_ stderr: String, _ exitCode: Int32) -> SetupOutcome {
        SetupOutcome(stdout: "", stderr: stderr, exitCode: exitCode)
    }
}
