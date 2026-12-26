import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVPresentation
import RVTheme
import RVUndo

/// `rv undo`: in a folder whose box has an agent running, rewind that
/// agent's last turn (`UndoTurns`). Elsewhere, put back what a command
/// deleted or wrote over, from the copies rv kept before it ran.
/// Restoring never overwrites anything, and it is the person's call: it
/// needs a terminal. Listing does not.
struct Undo: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "undo",
        abstract: "Rewind a box agent's last turn, or restore what a command deleted or wrote over."
    )

    @Argument(help: "Which copy (from --list). Default: the newest one for this project.")
    var id: String?

    @Flag(name: .long, help: "List the box's turns, or the copies rv kept for this project.")
    var list = false

    @Option(name: .long, help: "The box seat whose turns to rewind: main (the default) or a joining agent's branch, such as rv/codex-1.")
    var seat: String?

    @Flag(name: .long, help: "The copies rv kept for this project, even in a box whose agent runs.")
    var copies = false

    func run() async throws {
        let probe = ThemeProbeFactory.live(jsonFlag: false, robotFlag: false, plainFlag: false, noColorFlag: false)
        let palette = probe.palette(mode: .pretty)
        guard let home = CLIProcess.home() else { try CommandContext.failHomeMissing(command: "undo") }
        // An agent works in a box here: undo rewinds its turns, in the box.
        let chosenSeat: String?
        switch BoxAttachRequest.turnSeat(seat) {
        case .success(let value): chosenSeat = value
        case .failure(let refusal):
            print("  --seat takes main or a joining agent's branch, such as rv/codex-1 (not \(UndoText.plain(refusal.raw)))")
            throw ExitCode(1)
        }
        if copies, seat != nil {
            print("  --copies and --seat don't go together: --seat picks a box seat's turns, --copies rv's copies.")
            throw ExitCode(1)
        }
        // A holder socket left behind with no agent running answers "not
        // running": then, as with --copies, this is about rv's copies.
        if id == nil, copies == false, let target = UndoTurns.target(cwd: FileManager.default.currentDirectoryPath) {
            let tty = TTYCapability(stdinIsTTY: CLIProcess.stdinIsTTY(), stdoutIsTTY: probe.stdoutIsTTY, ci: false)
            let screen = UndoTurnScreen(base: UndoScreen(palette: palette, home: home.rawValue))
            if try UndoTurns.run(target, seat: chosenSeat, list: list, screen: screen, terminal: allowsInteractiveAllowOnce(tty)) {
                return
            }
        } else if seat != nil {
            print("  --seat picks a seat in a running box; no agent runs in a box here.")
            throw ExitCode(1)
        }
        let store = UndoStore.inConfigDirectory(RVPolicyPaths.configDirectory(home: home))
        let now = Date()
        UndoKeeper.prune(store, now: now)
        let cwd = FileManager.default.currentDirectoryPath
        let project = UndoKeeper.project(from: cwd)
        // A project's copies here; copies of files outside it where the
        // agent worked when the write ran (`UndoManifest.isOffered`).
        let moments = UndoMoment.all(in: store.list().filter { $0.isOffered(repository: project, cwd: cwd) })
        // A box's landing, when it is newer than any copy: the whole landing goes back.
        if id == nil, list == false, self.copies == false,
            let landing = BoxLandingUndoRun.latest(cwd: cwd, home: home, newerThan: moments.first?.first.createdAt)
        {
            let tty = TTYCapability(stdinIsTTY: CLIProcess.stdinIsTTY(), stdoutIsTTY: probe.stdoutIsTTY, ci: false)
            try BoxLandingUndoRun.run(landing, home: home, palette: palette, terminal: allowsInteractiveAllowOnce(tty))
            return
        }
        let screen = UndoScreen(palette: palette, home: home.rawValue)
        // Keys taken out of files, when that is newer than any copy here.
        if id == nil, list == false, self.copies == false, InkPicker.available(environment: CLIProcess.environment()) {
            let secrets = SecretsEnvironment.live(home: home)
            if let clean = KeyFindRun.latestClean(secrets.configDirectory, newerThan: moments.first?.first.createdAt) {
                let (lines, code) = KeyFindRun.undo(clean, secrets: secrets, home: home.rawValue, ink: screen.ink, ask: { $0.ask() })
                lines.forEach { print($0) }
                if code != 0 { throw ExitCode(code) }
                return
            }
        }
        if list {
            screen.list(moments).forEach { print($0) }
            return
        }
        // Several moments, a person at a terminal: they pick one (the
        // picker's Enter replaces the y/N question; Esc changes nothing).
        if id == nil, moments.count > 1, InkPicker.available(environment: CLIProcess.environment()) {
            try pickAndRestore(moments, store: store, screen: screen, now: now, palette: palette)
            return
        }
        let picked = id.map { wanted in moments.first { $0.copies.contains { $0.id == wanted } } } ?? moments.first
        if let id, picked == nil {
            screen.unknown(id).forEach { print($0) }
            throw ExitCode(1)
        }
        guard let moment = picked else {
            // Nothing to do is not a failure (ExitStatus.ok).
            screen.none(repository: project).forEach { print($0) }
            return
        }
        let tty = TTYCapability(stdinIsTTY: CLIProcess.stdinIsTTY(), stdoutIsTTY: probe.stdoutIsTTY, ci: false)
        let terminal = allowsInteractiveAllowOnce(tty)
        if moment.inProject.isEmpty == false {
            screen.summary(moment).forEach { print($0) }
            guard moment.isKept else { throw ExitCode(1) }
            guard terminal else {
                screen.needsTerminal(others: id == nil ? moments : []).forEach { print($0) }
                throw ExitCode(1)
            }
        }
        if let place = moment.projectRoot {
            print(screen.question(repository: place), terminator: "")
            // No is the default: restoring is a choice the person makes out loud.
            let answer = (readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()
            guard answer == "y" || answer == "yes" else {
                print("  Nothing changed.")
                return
            }
        }
        try Self.restore(moment, store: store, screen: screen, palette: palette, now: now, terminal: terminal)
    }

    /// Puts all of `moment` back and says so. One copy that can't go back
    /// stops none of the others.
    static func restore(
        _ moment: UndoMoment, store: UndoStore, screen: UndoScreen, palette: Palette, now: Date, terminal: Bool
    ) throws {
        var failed = false
        for manifest in moment.inProject where manifest.kind != .skipped {
            let restoring = ContinuousClock.now
            do throws(UndoRestoreRefusal) {
                let outcome = try UndoRestore.restore(
                    manifest, from: store, into: manifest.repoRoot, now: manifest.createdAt)
                let took = ContinuousClock.now - restoring
                let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
                screen.restored(outcome, store: store, manifest: manifest, seconds: seconds).forEach { print($0) }
            } catch {
                print("\(screen.ink.stopped) \(UndoText.plain(error.note))")
                failed = true
            }
        }
        if let outside = moment.outside {
            try UndoOutsideFlow.run(outside, store: store, screen: screen, palette: palette, now: now, terminal: terminal)
        }
        if failed { throw ExitCode(1) }
    }

    /// `rv undo` with several moments kept, at a terminal with a person:
    /// the picker, the files that come back under it, Enter rewinds.
    private func pickAndRestore(
        _ moments: [UndoMoment], store: UndoStore, screen: UndoScreen, now: Date, palette: Palette
    ) throws {
        let ink = screen.ink
        let width = min(80, terminalColumns(isTerminal: true))
        print(screen.pickerHeader(width: width))
        print("")
        guard let index = InkPicker(ink: ink).run(screen.pickerItems(moments, now: now)) else {
            print("  Nothing changed.")
            return
        }
        let moment = moments[index]
        guard moment.isKept else {
            screen.summary(moment).forEach { print($0) }
            throw ExitCode(1)
        }
        try Self.restore(moment, store: store, screen: screen, palette: palette, now: now, terminal: true)
        if moment.projectRoot != nil {
            print("")
            print(ink.hint("See what came back:", command: "git status"))
        }
    }
}

/// The words of `rv undo`: the v3 "Kept a copy first" frame, in rv ink.
///
///     ◆ rv undo nothing kept for ~/code/app in the last 7 days
///     ✓ Back, 14 files. Nothing was overwritten. [0.3s]
///       The agent's version is src/main.py.from-agent.
struct UndoScreen {
    private typealias Glyph = CommandVocabulary.Glyph

    let palette: Palette
    let home: String
    var timeZone: TimeZone = .current

    var ink: Ink { Ink(palette) }

    /// `~/code/app` for a path under home.
    func shown(_ path: String) -> String {
        let trimmed = home.hasSuffix("/") ? String(home.dropLast()) : home
        guard trimmed.count > 1 else { return path }
        if path == trimmed { return "~" }
        return path.hasPrefix(trimmed + "/") ? "~" + path.dropFirst(trimmed.count) : path
    }

    func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    /// `14 files · 2,314 lines` (file copies), or `14 files · 86 KB` when
    /// lines are unknown (git copies, clones).
    static func amount(_ tally: UndoTally) -> String {
        let files = tally.files == 1 ? "1 file" : "\(TryScreen.grouped(tally.files)) files"
        if let lines = tally.lines, lines > 0 { return "\(files) · \(lines == 1 ? "1 line" : "\(TryScreen.grouped(lines)) lines")" }
        if tally.bytes > 0 { return "\(files) · \(UndoSize.words(tally.bytes))" }
        return files
    }

    /// Manifest text (the person's own files, so anything running as them
    /// could have written it), safe for the terminal.
    private func plain(_ text: String) -> String { UndoText.plain(text) }

    /// The command, and what rv kept before it.
    func summary(_ moment: UndoMoment) -> [String] {
        let first = moment.first
        let head = "  \(ink.detail(clock(first.createdAt)))  \(plain(first.host))  \(plain(first.command))   "
            + ink.detail(first.reason.rawValue)
        let indent = "         "
        let kept = moment.isKept ? "rv kept a copy first: \(amount(moment))" : "rv kept no copy."
        return ["", head, indent + "\(ink.name(Glyph.rv.rawValue)) \(kept)"]
            + moment.notes.map { indent + ink.detail(plain($0)) } + [""]
    }

    /// `14 files · 86 KB`, or `HEAD at 9f2c1e0` for a copy of where a
    /// branch was, with nothing unsaved.
    private func amount(_ moment: UndoMoment) -> String {
        let tally = moment.tally
        if tally.files == 0, let git = moment.copies.first(where: { $0.git != nil })?.git {
            return "HEAD at \(plain(String(git.head.prefix(7))))"
        }
        return Self.amount(tally)
    }

    func question(repository: String) -> String {
        "  Restore into \(shown(repository))?  \(ink.detail("[y/N]")) "
    }

    /// `✓ Back, 14 files. Nothing was overwritten. [0.3s]`
    func restored(
        _ outcome: UndoRestoreOutcome, store: UndoStore, manifest: UndoManifest, seconds: Double? = nil
    ) -> [String] {
        switch outcome {
        case .branch(let branch):
            return [ink.doneLine("Back, on branch \(ink.name(plain(branch))). Nothing was overwritten.", seconds: seconds)]
        case .branchBeside(let branch):
            return [ink.doneLine(
                "Back, as branch \(ink.name(plain(branch))). You're on the branch you were on, unsaved work and all.",
                seconds: seconds)]
        case .files(let restored, let left, let swapped):
            let files = restored == 1 ? "1 file" : "\(TryScreen.grouped(restored)) files"
            let isBack = restored > 0 || left.isEmpty == false
            var lines = [ink.doneLine(
                isBack ? "Back, \(files). Nothing was overwritten." : "Every file is as it was. Nothing to put back.",
                seconds: seconds)]
            let theirs = swapped.compactMap { put in
                put.beside.map { PathText.deletingLastComponent(put.path).isEmpty
                    ? $0 : PathText.deletingLastComponent(put.path) + "/" + $0 }
            }
            if theirs.isEmpty == false {
                let versions = theirs.count == 1 ? "The agent's version is" : "The agent's versions are"
                lines.append("  " + ink.detail("\(versions) \(few(theirs))."))
            }
            if left.isEmpty == false {
                lines.append("  " + ink.detail("Already there, so left alone: \(few(left))."))
                let copy = manifest.git?.stash.map { "commit \(plain(String($0.prefix(7))))" }
                    ?? shown(store.dataDirectory(of: manifest).path)
                lines.append("  " + ink.detail("Their copy is in \(copy)."))
            }
            return lines
        case .putBack(let files):
            return [ink.doneLine(UndoOutsideFlow.putBackWords(files), seconds: seconds)]
        }
    }

    /// `a.txt, b.txt and 12 more`.
    private func few(_ paths: [String]) -> String {
        let shown = paths.prefix(Self.previewFiles).map(plain).joined(separator: ", ")
        return paths.count > Self.previewFiles ? "\(shown) and \(paths.count - Self.previewFiles) more" : shown
    }

    func list(_ moments: [UndoMoment]) -> [String] {
        guard moments.isEmpty == false else { return none(repository: nil) }
        return moments.map { moment in
            let first = moment.first
            return "  \(ink.detail(clock(first.createdAt)))  \(plain(first.host))  \(plain(first.command))   "
                + ink.detail(moment.isKept ? amount(moment) : "no copy") + "   \(plain(first.id))"
        }
    }

    /// `◆ rv undo nothing kept for ~/code/app in the last 7 days`
    func none(repository: String?) -> [String] {
        let place = repository.map { "for \(shown($0))" } ?? "here"
        return [ink.rv("undo") + ink.detail(" nothing kept \(place) in the last 7 days")]
    }

    /// `rv undo <id>` with an id no copy kept here has.
    func unknown(_ id: String) -> [String] {
        ["\(ink.stopped) No copy kept here has the id \(plain(id)). Nothing changed.",
         ink.hint("Every copy, with its id:", command: "\(CommandVocabulary.Command.undo.invocation) --list")]
    }

    /// Off a terminal: never a question. With `others` (several moments
    /// kept) the list, then the exact command that restores one.
    func needsTerminal(others: [UndoMoment] = []) -> [String] {
        let undo = CommandVocabulary.Command.undo.invocation
        guard others.count > 1, let newest = others.first?.first else {
            return ["Restoring is the person's call, at a terminal.", ink.hint("", command: undo)]
        }
        return ["Restoring is the person's call, at a terminal.", ""] + list(others) + [
            "",
            ink.hint("Restore one, in your terminal:", command: "\(undo) \(plain(newest.id))"),
        ]
    }

    /// `◆ rv undo  pick a moment            ↑↓ move  ⏎ rewind  esc`.
    func pickerHeader(width: Int) -> String {
        ink.header(CommandVocabulary.Command.undo.rawValue, note: "pick a moment", right: "↑↓ move  ⏎ rewind  esc", width: width)
    }

    /// `4m   claude   rm -rf src/legacy   12 files`, and under the list the
    /// files that come back.
    func pickerItems(_ moments: [UndoMoment], now: Date) -> [InkPicker.Item] {
        let ages = moments.map { StatusViewModel.age(from: $0.first.createdAt, to: now) }
        let hosts = moments.map { plain($0.first.host) }
        let commands = moments.map { TuneScreen.clipped(plain($0.first.command), to: 40) }
        let ageWidth = (ages.map(\.count).max() ?? 0) + 3
        let hostWidth = (hosts.map(\.count).max() ?? 0) + 3
        let commandWidth = (commands.map(\.count).max() ?? 0) + 3
        return moments.indices.map { index in
            let moment = moments[index]
            let row = ink.detail(pad(ages[index], ageWidth)) + pad(hosts[index], hostWidth)
                + pad(commands[index], commandWidth) + ink.detail(moment.isKept ? amount(moment) : "no copy")
            // Typing a file's name finds the commands that took it.
            let words = [moment.first.host, moment.first.command] + moment.paths.prefix(200)
            return InkPicker.Item(row: row, search: words.joined(separator: " "), preview: preview(moment))
        }
    }

    /// The files that come back, a few at most.
    func preview(_ moment: UndoMoment) -> [String] {
        guard moment.isKept else { return moment.notes.prefix(2).map { "  " + ink.detail(plain($0)) } }
        let paths = moment.paths
        guard paths.isEmpty == false else {
            return ["  \(ink.mark(.kept)) " + ink.detail("\(amount(moment)) of unsaved work")]
        }
        let shown = paths.prefix(Self.previewFiles).map { "  \(ink.mark(.kept)) \(shown(plain($0)))" }
        let more = paths.count - shown.count
        return shown + (more > 0 ? ["  " + ink.detail("+ \(more) more")] : [])
    }

    static let previewFiles = 6

    private func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text + " " : text + String(repeating: " ", count: width - text.count)
    }
}
