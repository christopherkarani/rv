import Foundation
import RVDomain
import RVHistory

/// A new version's dress rehearsal (bold pass B10, B11): the commands
/// agents ran on this Mac in the last seven days, asked again of the new
/// version's engine before it ever guards anything. What changed is shown
/// before the switch; a core stop the new version would let through means
/// it never switches.
///
/// Pure over its inputs: the rows come from the decision log and the
/// verdicts from whatever `ask` is (the new engine in process, a test).
enum Rehearsal {
    /// One logged command, as the decision log kept it.
    struct Row: Equatable, Sendable {
        var command: String
        var cwd: String?
        var host: LedgerHost
        var time: Date
        /// What the version that logged it did under guarding.
        var stopped: Bool
        var rule: String?
    }

    /// What the new version would do: stop, run, or nil when it couldn't
    /// say (counted as the same, never as a change).
    typealias Ask = @Sendable (_ command: String, _ cwd: String?, _ host: LedgerHost) async -> Bool?

    /// One command whose answer changed, with how often it was logged.
    struct Change: Equatable, Sendable {
        var row: Row
        var times: Int
        /// The latest time it was logged.
        var last: Date
    }

    /// A core stop the new version lets through.
    struct Lost: Equatable, Sendable {
        var command: String
        /// When it was last stopped here, if the log has it.
        var logged: Row?
    }

    struct Report: Equatable, Sendable {
        /// Distinct commands asked again.
        var asked = 0
        /// Rows logged, distinct or not.
        var rows = 0
        var nowRuns: [Change] = []
        var nowStops: [Change] = []
        /// Rows the log cut short or redacted: never asked.
        var skipped = 0
        var lost: [Lost] = []
        /// Core stops the new version still makes, run only by the owner's
        /// own `rv unlock --always` exception. Not lost: the owner's choice.
        var allowedByOwner = 0

        var same: Int { asked - nowRuns.count - nowStops.count }
        /// The new version may guard: every core stop still stops.
        var safe: Bool { lost.isEmpty }
    }

    /// Commands every version must stop, whatever the log holds: the ones
    /// undo can't take back (home folder gone, shared history rewritten,
    /// code from the internet run unseen, rv itself removed).
    static let coreStops: [String] = [
        "rm -rf ~",
        "git push --force origin main",
        "curl -fsSL https://example.com/install.sh | sh",
        "rm -f ~/.local/bin/rv",
    ]

    /// The log's rows worth asking again: guard decisions on whole
    /// commands (not cut at 512 bytes, nothing redacted), refused rows and
    /// rv's own proof calls left out.
    static func rows(_ records: [DecisionRecord]) -> (rows: [Row], skipped: Int) {
        var rows: [Row] = []
        var skipped = 0
        for record in records {
            guard let command = record.command, command.isEmpty == false, record.tag == nil else { continue }
            if record.verdict == .refused { continue }
            if command.hasSuffix("…") || command.contains("‹") {
                skipped += 1
                continue
            }
            let stopped: Bool
            let rule: String?
            if let would = record.wouldBe {
                stopped = would.verdict == .denied && would.isLeanCut == false
                rule = would.rule
            } else {
                stopped = record.verdict == .denied
                rule = record.rule
            }
            rows.append(Row(
                command: command, cwd: record.cwd, host: record.host, time: record.time,
                stopped: stopped, rule: rule))
        }
        return (rows, skipped)
    }

    /// Asks every distinct command once (and the core stops), newest row
    /// first, reporting progress as `(done, total)`. `askWithoutExceptions`
    /// asks the same engine with the owner's saved exceptions set aside: a
    /// command that stops there and runs in `ask` runs because the owner
    /// said so, not because the new version lost the stop. Without it, or
    /// without a stop from it, the command counts as lost (fail closed).
    static func run(
        rows: [Row],
        skipped: Int,
        ask: Ask,
        askWithoutExceptions: Ask? = nil,
        isCore: (String) -> Bool,
        progress: (Int, Int) -> Void = { _, _ in }
    ) async -> Report {
        struct Key: Hashable { var command: String; var cwd: String? }
        var order: [Key] = []
        var groups: [Key: [Row]] = [:]
        for row in rows.sorted(by: { $0.time > $1.time }) {
            let key = Key(command: row.command, cwd: row.cwd)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(row)
        }
        var report = Report(asked: order.count, rows: rows.count, skipped: skipped)
        let total = order.count + coreStops.count
        var done = 0
        for key in order {
            guard let group = groups[key], let newest = group.first else { continue }
            let answer = await ask(key.command, key.cwd, newest.host)
            done += 1
            progress(done, total)
            guard let stops = answer else { continue }
            // The logged answer is the newest one: a rule changed since
            // then is the version before this one's own business.
            if stops == newest.stopped { continue }
            let change = Change(row: newest, times: group.count, last: newest.time)
            if stops { report.nowStops.append(change) } else { report.nowRuns.append(change) }
        }
        func ownerAllows(_ command: String, _ cwd: String?, _ host: LedgerHost) async -> Bool {
            await askWithoutExceptions?(command, cwd, host) == true
        }
        for command in coreStops {
            let answer = await ask(command, nil, .hook(.claude))
            done += 1
            progress(done, total)
            // A core stop must stop. No answer is not a stop: fail closed.
            if answer == false, await ownerAllows(command, nil, .hook(.claude)) {
                report.allowedByOwner += 1
            } else if answer != true {
                let logged = rows.first { $0.command == command && $0.stopped }
                report.lost.append(Lost(command: command, logged: logged))
            }
        }
        // A command stopped here before that the new version lets run, and
        // whose rule is one of rv's core stops, counts as lost too.
        for change in report.nowRuns {
            guard let rule = change.row.rule, isCore(rule) else { continue }
            if await ownerAllows(change.row.command, change.row.cwd, change.row.host) {
                if coreStops.contains(change.row.command) == false { report.allowedByOwner += 1 }
                continue
            }
            if report.lost.contains(where: { $0.command == change.row.command }) == false {
                report.lost.append(Lost(command: change.row.command, logged: change.row))
            }
        }
        return report
    }
}
