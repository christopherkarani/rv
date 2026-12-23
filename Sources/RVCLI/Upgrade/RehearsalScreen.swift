import Foundation
import RVHistory
import RVTheme

/// The rehearsal's lines, as the bold pass draws them (B10, B11):
///
///     ⠋ Rehearsing    ▇▇▇▇▇▇░░░░  812 of 1,284 from your last 7 days
///     ◐ 0.4.1 answers 2 of your last 1,284 commands differently
///     ▌ now runs   rm -rf node_modules     stopped twice last week
///     ▌ now stops  curl get.acme.sh | sh   ran once, Tuesday
///       1,282 the same · every core stop still stops
///
/// or, when a core stop gets through, the stop it lost and NOT SWITCHED.
struct RehearsalScreen {
    var ink: Ink
    /// The version guarding now, and the one rehearsing.
    var from: String
    var to: String
    var home: String
    /// Where the lines start: install.sh's own lead, so they sit under its steps.
    var margin = "  "
    var calendar = Calendar.current

    static let progressWords = "Rehearsing"
    static let shownChanges = 5

    func progressTail(done: Int64, total: Int64) -> String {
        "\(TryScreen.grouped(Int(done))) of \(TryScreen.grouped(Int(total))) from your last 7 days"
    }

    /// The line the progress step ends on.
    func result(_ report: Rehearsal.Report, seconds: Double) -> InkStepEnd {
        if report.safe == false {
            return .stopped("\(to) would let a core stop through")
        }
        let changed = report.nowRuns.count + report.nowStops.count
        if changed > 0 {
            return .watched("\(to) answers \(TryScreen.grouped(changed)) of your last \(TryScreen.grouped(report.asked)) commands differently")
        }
        var detail = report.asked == 0
            ? "no commands logged in the last 7 days · \(coreStops(report))"
            : "same answers on \(TryScreen.grouped(report.asked)) commands from your last 7 days"
        if report.skipped > 0 { detail += " · \(TryScreen.grouped(report.skipped)) cut short, not asked" }
        if let time = Ink.worthTiming(seconds) { detail += " " + time }
        return .done(SetupScreen.column("Rehearsed"), detail: detail)
    }

    /// The changed commands, then the count of the rest. Empty when nothing
    /// changed or a core stop was lost (the card says that instead).
    func changes(_ report: Rehearsal.Report, now: Date) -> [String] {
        guard report.safe, report.nowRuns.count + report.nowStops.count > 0 else { return [] }
        var lines: [String] = []
        let shownRuns = report.nowRuns.prefix(Self.shownChanges)
        let shownStops = report.nowStops.prefix(Self.shownChanges)
        for change in shownRuns {
            lines.append(margin + ink.bar(.good, pad("now runs", 11) + pad(Self.short(change.row.command), 24)
                + ink.detail(was("stopped", change, now: now))))
        }
        for change in shownStops {
            lines.append(margin + ink.bar(.bad, pad("now stops", 11) + pad(Self.short(change.row.command), 24)
                + ink.detail(was("ran", change, now: now))))
        }
        let hidden = report.nowRuns.count - shownRuns.count + report.nowStops.count - shownStops.count
        var tail = "\(TryScreen.grouped(report.same)) the same · \(coreStops(report))"
        if hidden > 0 { tail = "and \(TryScreen.grouped(hidden)) more · " + tail }
        if report.skipped > 0 { tail += " · \(TryScreen.grouped(report.skipped)) cut short, not asked" }
        lines.append(margin + "  " + ink.detail(tail))
        return lines
    }

    /// The stop the new version lost, as a card, and that nothing changed.
    func lost(_ report: Rehearsal.Report, now: Date) -> [String] {
        guard let first = report.lost.first else { return [] }
        var lines = ["", margin + ink.bar(.bad, ink.name(Self.short(first.command, limit: 60)))]
        if let logged = first.logged {
            var context = [Self.when(logged.time, now: now, calendar: calendar), logged.host.rawValue]
            if let cwd = logged.cwd { context.append(SetupScreenWords.tilde(cwd, home: home)) }
            lines.append(margin + ink.bar(.bad, ink.detail(context.joined(separator: " · "))))
            lines.append(margin + ink.bar(.bad, "\(from) stopped it. \(to) would have let it run."))
        } else {
            lines.append(margin + ink.bar(.bad, "rv stops it on every Mac. \(to) would have let it run."))
        }
        if report.lost.count > 1 {
            let more = report.lost.count - 1
            lines.append(margin + "  " + ink.detail("and \(more) more core \(more == 1 ? "stop" : "stops")"))
        }
        lines.append("")
        lines.append(margin + ink.name("rv \(from) is still guarding this Mac. Nothing changed."))
        lines.append(margin + ink.detail("\(to) only ever ran in the rehearsal. It is off this Mac again."))
        return lines
    }

    // MARK: Words

    /// `every core stop still stops`, or how many the owner's own
    /// exceptions let run.
    private func coreStops(_ report: Rehearsal.Report) -> String {
        switch report.allowedByOwner {
        case 0: return "every core stop still stops"
        case 1: return "1 core stop runs because you allowed it"
        default: return "\(TryScreen.grouped(report.allowedByOwner)) core stops run because you allowed them"
        }
    }

    private func was(_ verb: String, _ change: Rehearsal.Change, now: Date) -> String {
        switch change.times {
        case 1: return "\(verb) once, \(Self.when(change.last, now: now, calendar: calendar, withTime: false))"
        case 2: return "\(verb) twice last week"
        default: return "\(verb) \(TryScreen.grouped(change.times)) times last week"
        }
    }

    private func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text + "  " : text.padding(toLength: width, withPad: " ", startingAt: 0)
    }

    /// One line of a command: newlines folded, long ones cut with `…`.
    static func short(_ command: String, limit: Int = 40) -> String {
        let flat = command.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
    }

    /// `today 14:02`, `yesterday 09:12`, `Tuesday 14:02` within the week.
    static func when(_ date: Date, now: Date, calendar: Calendar, withTime: Bool = true) -> String {
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.timeZone = calendar.timeZone
        time.dateFormat = "HH:mm"
        let day: String
        if calendar.isDate(date, inSameDayAs: now) {
            day = "today"
        } else if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            day = "yesterday"
        } else {
            day = WeekReport.weekdayName(date, calendar: calendar)
        }
        return withTime ? "\(day) \(time.string(from: date))" : day
    }
}
