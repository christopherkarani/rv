import Foundation
import RVDomain
import RVHistory
import RVPresentation
import RVTheme

/// The words `rv uninstall` opens with (bold pass B6): what rv did for this
/// person, read from rv's own records, and one grey line offering a pause.
/// No question, no guilt.
struct UninstallOpening: Equatable, Sendable {
    /// When rv first came to this Mac, when rv can tell.
    var since: Date?
    /// Commands rv checked and stopped, from the decision log.
    var checked: Int
    var stopped: Int
    /// The decision log's first day, when it starts after `since` (the
    /// log keeps 7 days): the count then says where it starts.
    var logSince: Date?

    static let pauseLine = "Only in the way right now? "
    static let pauseCommand = "rv pause 1h"
    static let pauseTail = " keeps everything."

    /// `on this Mac since 7 Dec`.
    func headerRight(calendar: Calendar = .current) -> String? {
        since.map { "on \(SetupScreenWords.machine) since \(SetupScreenWords.day($0, calendar: calendar))" }
    }

    /// `13 days · 18,402 commands checked · 14 stopped`.
    func statsLine(now: Date, calendar: Calendar = .current, ink: Ink) -> String? {
        var parts: [String] = []
        if let since {
            let days = max(1, calendar.dateComponents([.day], from: since, to: now).day.map { $0 + 1 } ?? 1)
            parts.append(days == 1 ? "1 day" : "\(days) days")
        }
        guard checked > 0 || parts.isEmpty == false else { return nil }
        var commands = ink.name(Self.number(checked)) + (checked == 1 ? " command checked" : " commands checked")
        if let logSince { commands += " since " + SetupScreenWords.day(logSince, calendar: calendar) }
        parts.append(commands)
        parts.append(ink.name(Self.number(stopped)) + " stopped")
        return parts.joined(separator: " · ")
    }

    static func number(_ value: Int) -> String {
        let format = NumberFormatter()
        format.numberStyle = .decimal
        format.locale = Locale(identifier: "en_US")
        return format.string(from: NSNumber(value: value)) ?? String(value)
    }

    /// Reads it from rv's config dir: the install record's first day, else
    /// the rvd-state marker's; the counts from every day the log kept.
    static func read(layout: OwnedPaths, now: Date) -> UninstallOpening {
        let config = URL(fileURLWithPath: layout.configDirectory, isDirectory: true)
        var since = InstallRecord.read(configDirectory: layout.configDirectory).since
        if since == nil {
            since = (try? FileManager.default.attributesOfItem(atPath: layout.rvdStateMarker))?[.creationDate] as? Date
        }
        let log = DecisionLog(configDirectory: config)
        let first = log.dayFiles().first.flatMap(SetupSummary.day)
        let records = log.records(since: first ?? now.addingTimeInterval(-8 * 86_400), now: now)
        var checked = 0
        var stopped = 0
        for record in records {
            checked += 1
            if case .denied = record.verdict { stopped += 1 }
        }
        if since == nil { since = first }
        var logSince: Date?
        if let first, let since, first.timeIntervalSince(since) > 86_400 { logSince = first }
        return UninstallOpening(since: since, checked: checked, stopped: stopped, logSince: logSince)
    }
}

/// `rv uninstall`'s screen (bold pass B5–B7): the install record played
/// backwards, newest first, one step per kind, while the header's count
/// falls to 0; then rv looks again before it says it is off. Never a
/// shimmer: leaving is not celebrated.
struct UninstallScreen: UninstallPhases {
    var steps: InkSteps
    let plan: TakeBackPlan
    /// Rows from the header line to where this screen's first line goes
    /// (the opener the command printed above it).
    let headerRowsAbove: Int
    let headerRight: String?
    var done: Set<TakeBackPlan.Group> = []
    private var shownLeft: Int?
    var ink: Ink { steps.ink }

    static let minimumNs: UInt64 = 500_000_000

    init(steps: InkSteps, plan: TakeBackPlan, headerRowsAbove: Int, headerRight: String?) {
        self.steps = steps
        self.plan = plan
        self.headerRowsAbove = headerRowsAbove
        self.headerRight = headerRight
    }

    static func header(right: String?, ink: Ink, width: Int) -> String {
        ink.header("uninstall", right: right, width: width)
    }

    // MARK: The count in the header

    /// `Taking back 54 things, newest first`, and the header says `54 left`.
    mutating func takingBack() {
        steps.line()
        let what = plan.count == 0 ? "what rv left here" : Self.things(plan.count)
        steps.line(steps.margin + "Taking back \(what), newest first", pause: 300_000_000)
        showLeft(plan.count, tick: false)
    }

    /// Marks `group` taken back and counts the header down to what is left.
    mutating func took(_ group: TakeBackPlan.Group) {
        done.insert(group)
        showLeft(plan.left(after: done), tick: true)
    }

    private mutating func showLeft(_ left: Int, tick: Bool) {
        let from = shownLeft ?? left
        shownLeft = left
        let width = max(40, min(steps.columns == 0 ? 66 : steps.columns, 80) - 2)
        let paint: (Int) -> Void = { [steps, headerRowsAbove, ink] value in
            steps.rewrite(rowsUp: headerRowsAbove + steps.rowsWritten,
                          Self.header(right: "\(value) left", ink: ink, width: width))
        }
        guard tick, steps.animate, from > left else {
            paint(left)
            return
        }
        // The count ticks down, never jumps: about 40 ms a number, 12 at most.
        let frames = min(from - left, 12)
        for frame in 1...frames {
            paint(from - (from - left) * frame / frames)
            steps.hold(ns: 40_000_000)
        }
    }

    static func things(_ count: Int) -> String { count == 1 ? "1 thing" : "\(count) things" }

    // MARK: Parked folders and boxes

    mutating func parkedStarting(_ count: Int) {
        steps.begin(count == 1 ? "Bringing a parked folder home" : "Bringing \(count) parked folders home")
    }

    /// `✓ 1 parked folder  ~/code/app is home again`.
    mutating func parkedHome(_ folders: [String], home: String) {
        let shown = folders.map { SetupScreenWords.tilde($0, home: home) }
        let words = folders.count == 1 ? "1 parked folder" : "\(folders.count) parked folders"
        let detail = folders.count == 1 ? "\(shown[0]) is home again" : "home again"
        steps.finish(minimum: Self.minimumNs) { _ in .done(Self.column(words), detail: detail) }
        took(.parked)
    }

    /// A folder that can't come home: nothing else is touched.
    mutating func parkedStuck(_ folder: String, why: String, home: String) {
        steps.finish(minimum: 0) { _ in .stopped("\(SetupScreenWords.tilde(folder, home: home)) can't come home") }
        steps.detail(why)
        steps.line()
        steps.line(steps.margin + ink.name("rv is still on \(SetupScreenWords.machine). Nothing was removed."))
        steps.line(ink.hint("Bring it home by hand, then try again:", command: "rv doctor"))
    }

    /// `.rv-saved-*` folders from before rv knew their place: they stay.
    mutating func parkedUnknown(_ folders: [String], home: String) {
        for folder in folders {
            steps.detail("\(SetupScreenWords.tilde(folder, home: home)) stays: rv can't tell where it came from")
        }
    }

    // MARK: MCP servers

    mutating func mcpStarting() {
        steps.begin("Giving MCP servers back")
    }

    /// `✓ 29 MCP servers  back with their 9 apps`.
    mutating func mcpGivenBack(servers: Int, apps: Int) {
        let words = servers == 1 ? "1 MCP server" : "\(servers) MCP servers"
        let detail = apps == 1 ? "back with its app" : "back with their \(apps) apps"
        steps.finish(minimum: Self.minimumNs) { _ in .done(Self.column(words), detail: detail) }
        took(.mcp)
    }

    /// A host file rv can't rewrite: nothing else is touched, so no app is
    /// left pointing at an rv that is gone.
    mutating func mcpStuck(_ why: String) {
        steps.finish(minimum: 0) { _ in .stopped("Couldn't give the MCP servers back") }
        steps.detail(why)
        steps.line()
        steps.line(steps.margin + ink.name("rv is still on \(SetupScreenWords.machine). Nothing was removed."))
        steps.line(ink.hint("Give them back one app at a time:", command: "rv mcp remove cursor"))
    }

    // MARK: UninstallPhases

    mutating func agentsStarting() {
        steps.begin("Taking rv off your agents")
    }

    mutating func agentsEnded(_ removed: Set<HookHost>?) {
        guard let removed else {
            steps.finish(minimum: Self.minimumNs) { _ in .stopped("Couldn't take rv off your agents") }
            return
        }
        let words = removed.isEmpty ? "No agent had rv's hook" : SetupScreenWords.agents(removed.count)
        let detail = removed.isEmpty ? nil : SetupScreenWords.names(Array(removed))
        steps.finish(minimum: Self.minimumNs) { _ in .done(Self.column(words), detail: detail) }
        took(.agents)
    }

    mutating func serviceStarting() {
        steps.begin("Stopping rvd")
    }

    mutating func serviceEnded(judge: Bool?) {
        guard judge != nil else {
            steps.finish(minimum: Self.minimumNs) { _ in .stopped("Couldn't stop rvd") }
            return
        }
        let names = Self.uniqueLabels(plan.items(in: .services))
        if names.isEmpty {
            steps.finish(minimum: Self.minimumNs) { _ in .done("Stopped rvd") }
        } else {
            let words = names.count == 1 ? "1 service" : "\(names.count) services"
            steps.finish(minimum: Self.minimumNs) { _ in .done(Self.column(words), detail: names.joined(separator: ", ")) }
        }
        took(.services)
    }

    mutating func removingStarting() {
        steps.begin("Removing files")
    }

    mutating func filesRemoved(bin: String, home: String) {
        let files = plan.items(in: .files)
        let app = files.contains { $0.target.hasSuffix(".app") }
        let place = SetupScreenWords.tilde(bin, home: home) + (app ? " and RVApprovals.app" : "")
        if files.isEmpty {
            steps.finish(minimum: Self.minimumNs) { _ in .done(Self.column("No files left"), detail: "in " + place) }
        } else {
            let words = files.count == 1 ? "1 file" : "\(files.count) files"
            steps.finish(minimum: Self.minimumNs) { _ in .done(Self.column(words), detail: place) }
        }
        took(.files)
        took(.other)
    }

    mutating func pathLinesStarting() {
        guard plan.items(in: .pathLine).isEmpty == false else { return }
        steps.begin("Cleaning your shell file")
    }

    mutating func pathLinesEnded(removed: [String], kept: [String], home: String) {
        if removed.isEmpty == false {
            let words = removed.count == 1 ? "1 line" : "\(removed.count) lines"
            let files = removed.map { SetupScreenWords.tilde($0, home: home) }.joined(separator: ", ")
            steps.finish(minimum: 400_000_000) { _ in .done(Self.column(words), detail: "the PATH line in \(files)") }
        } else if steps.stepOpen {
            steps.finish(minimum: 0) { _ in .none }
        }
        for file in kept {
            steps.line(steps.margin + "\(ink.watched) rv's PATH line is still in \(SetupScreenWords.tilde(file, home: home))")
            steps.detail("take out the line that ends with \(InstallerPathLine.marker)")
        }
        took(.pathLine)
    }

    /// A step that failed with the error still to come.
    mutating func failed() {
        guard steps.stepOpen else { return }
        steps.finish(minimum: 0) { _ in .stopped("rv couldn't finish removing itself") }
    }

    // MARK: Looking again, and the end

    mutating func lookingAgain() {
        steps.begin("Looking again")
    }

    /// `✓ Looked again  nothing of rv is running or wired in`, or what is.
    mutating func lookedAgain(_ left: [String]) {
        if left.isEmpty {
            steps.finish(minimum: 900_000_000) { _ in
                .done(Self.column("Looked again"), detail: "nothing of rv is running or wired in")
            }
        } else {
            steps.finish(minimum: 900_000_000) { _ in .watched("Looked again: \(left.joined(separator: ", ")) still here") }
        }
    }

    /// `✓ rv is off this Mac  54 things taken back [3.4s]`, no shimmer.
    mutating func verdict(seconds: Double, found: Date?, purged: Bool, clean: Bool) {
        steps.hold(ns: 600_000_000)
        let time = ink.timingIfWorthIt(seconds).map { " " + $0 } ?? ""
        let what = clean ? "rv is off \(SetupScreenWords.machine)" : "rv is mostly off \(SetupScreenWords.machine)"
        let count = plan.count == 0 ? "" : "  " + ink.detail(Self.things(plan.count) + " taken back")
        steps.verdict("\(clean ? ink.done : ink.watched) \(ink.name(what))\(count)\(time)", shimmer: false)
        if let found, clean {
            let tail = purged ? "" : ", apart from what you keep below"
            steps.detail("as rv found it on \(SetupScreenWords.day(found))\(tail)")
        }
    }

    /// `Kept, in case you come back   1.6 GB` and one row of what.
    mutating func kept(_ kept: UninstallKept, width: Int) {
        guard kept.rows.isEmpty == false else { return }
        steps.line()
        let left = steps.margin + ink.detail("Kept, in case you come back")
        let right = kept.totalBytes.map { ink.detail(UninstallKept.size($0)) } ?? ""
        let gap = max(2, width - Ink.visibleWidth(left) - Ink.visibleWidth(right))
        steps.line(left + (right.isEmpty ? "" : String(repeating: " ", count: gap) + right))
        steps.line(steps.margin + kept.oneLine)
    }

    /// The one-key reason's lines after the person pressed `digit` (nil:
    /// skipped). `sent`: the digit went out (analytics is on).
    mutating func reason(_ digit: Int?, sent: Bool) {
        guard let digit else { return }
        let choices = Self.reasons.enumerated().map { "\($0.offset + 1) \($0.element)" }
        let picked = choices[digit - 1]
        let rest = choices.enumerated().filter { $0.offset != digit - 1 }.map(\.element).joined(separator: "  ")
        steps.line("  " + ink.name(picked) + "  " + ink.detail(rest))
        steps.detail(sent ? "Thanks. That one digit is all that was sent." : "Thanks. Nothing was sent: analytics is off.")
    }

    static let reasons = ["too many stops", "slowed me down", "just trying it", "other"]

    /// `? What made you leave?  Enter skips` and the four keys.
    static func reasonQuestion(ink: Ink) -> String {
        let keys = reasons.enumerated().map { ink.command(String($0.offset + 1)) + " " + $0.element }.joined(separator: "  ")
        return "\(ink.command("?")) What made you leave?  \(ink.detail("Enter skips"))\n  \(keys) "
    }

    mutating func goodbye(purged: Bool = false) {
        steps.line()
        steps.line(steps.margin + "Your agents run unguarded now.")
        steps.line(ink.hint(purged ? "Come back any time:" : "Come back as you were:", command: "curl -fsSL rykanv.com/install | sh"))
    }

    /// Step words sit in one column, so the grey details line up.
    static func column(_ words: String) -> String {
        words.count >= 23 ? words : words.padding(toLength: 23, withPad: " ", startingAt: 0)
    }

    static func uniqueLabels(_ items: [TakeBackPlan.Item]) -> [String] {
        var seen = Set<String>()
        return items.map(\.label).filter { seen.insert($0).inserted }
    }
}

extension UninstallKept {
    /// `12 keys · undo 412 MB · boxes 1.1 GB · rules and log 38 MB`.
    var oneLine: String {
        rows.map { row in
            if row.label == "keys" { return row.detail.split(separator: " ").first.map { "\($0) keys" } ?? "keys" }
            return row.bytes.map { "\(row.label) \(UninstallKept.size($0))" } ?? row.label
        }.joined(separator: " · ")
    }
}

/// What a reinstall reads back (bold pass B12): when rv left, and what it
/// gave back. Kept in rv's config dir only when rv's data was kept.
struct LeftNote: Codable, Equatable, Sendable {
    static let fileName = "left.json"
    var leftAt: Date
    var version: String
    var mcpServers: Int
    var mcpApps: Int
    /// What stayed, in a few words: `12 keys · undo · boxes · rules and log`.
    var kept: String? = nil

    static func write(_ note: LeftNote, configDirectory: String) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard FileManager.default.fileExists(atPath: configDirectory),
              let data = try? encoder.encode(note) else { return }
        let path = configDirectory + "/" + fileName
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    static func read(configDirectory: String) -> LeftNote? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = FileManager.default.contents(atPath: configDirectory + "/" + fileName) else { return nil }
        return try? decoder.decode(LeftNote.self, from: data)
    }

    static func remove(configDirectory: String) {
        try? FileManager.default.removeItem(atPath: configDirectory + "/" + fileName)
    }
}
