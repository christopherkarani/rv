import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVTheme
import RVUndo

/// `rv undo`: in a folder whose box has an agent running, rewind that
/// agent's last turn (`UndoTurns`). Elsewhere, put back what a reset or
/// delete threw away, from the copy
/// rv kept before the command went through (watch mode, or after an
/// unlock). Restoring never overwrites anything, and it is the person's
/// call: it needs a terminal. Listing does not.
struct Undo: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "undo",
        abstract: "Rewind a box agent's last turn, or restore what a reset or delete removed."
    )

    @Argument(help: "Which copy (from --list). Default: the newest one for this repository.")
    var id: String?

    @Flag(name: .long, help: "List the box's turns, or the copies rv kept for this repository.")
    var list = false

    @Option(name: .long, help: "The box seat whose turns to rewind: main (the default) or a joining agent's branch, such as rv/codex-1.")
    var seat: String?

    @Flag(name: .long, help: "The copies rv kept for this repository, even in a box whose agent runs.")
    var copies = false

    func run() async throws {
        let probe = ThemeProbeFactory.live(jsonFlag: false, robotFlag: false, plainFlag: false, noColorFlag: false)
        let palette = Palette(for: ColorCapability(probe: probe, mode: .pretty), background: probe.background)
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
        let repository = UndoKeeper.repositoryRoot(from: cwd)
        // A repository's copies here; copies of files outside it where the
        // agent worked when the write ran (`UndoManifest.isOffered`).
        let copies = store.list().filter { $0.isOffered(repository: repository, cwd: cwd) }
        // A box's landing, when it is newer than any copy: the whole landing goes back.
        if id == nil, list == false, self.copies == false,
            let landing = BoxLandingUndoRun.latest(cwd: cwd, home: home, newerThan: copies.first?.createdAt)
        {
            let tty = TTYCapability(stdinIsTTY: CLIProcess.stdinIsTTY(), stdoutIsTTY: probe.stdoutIsTTY, ci: false)
            try BoxLandingUndoRun.run(landing, home: home, palette: palette, terminal: allowsInteractiveAllowOnce(tty))
            return
        }
        let screen = UndoScreen(palette: palette, home: home.rawValue)
        if list {
            screen.list(copies).forEach { print($0) }
            if copies.isEmpty { throw ExitCode(2) }
            return
        }
        let picked = id.map { wanted in copies.first { $0.id == wanted } } ?? copies.first
        guard let manifest = picked else {
            screen.none(repository: repository).forEach { print($0) }
            throw ExitCode(2)
        }
        let tty = TTYCapability(stdinIsTTY: CLIProcess.stdinIsTTY(), stdoutIsTTY: probe.stdoutIsTTY, ci: false)
        if manifest.kind == .outside {
            try UndoOutsideFlow.run(
                manifest, store: store, screen: screen, palette: palette, now: now,
                terminal: allowsInteractiveAllowOnce(tty))
            return
        }
        screen.summary(manifest).forEach { print($0) }
        guard manifest.kind != .skipped else { throw ExitCode(1) }
        guard allowsInteractiveAllowOnce(tty), let repository else {
            screen.needsTerminal().forEach { print($0) }
            throw ExitCode(1)
        }
        print(screen.question(repository: repository), terminator: "")
        // No is the default: restoring is a choice the person makes out loud.
        let answer = (readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        guard answer == "y" || answer == "yes" else {
            print("  Nothing changed.")
            return
        }
        let restoring = ContinuousClock.now
        do throws(UndoRestoreRefusal) {
            let outcome = try UndoRestore.restore(manifest, from: store, into: repository, now: manifest.createdAt)
            let took = ContinuousClock.now - restoring
            let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
            screen.restored(outcome, store: store, manifest: manifest, seconds: seconds).forEach { print($0) }
        } catch {
            print("\(screen.ink.stopped) \(UndoText.plain(error.note))")
            throw ExitCode(1)
        }
    }
}

/// The words of `rv undo`: the v3 "Kept a copy first" frame, in rv ink.
///
///     ◆ rv undo nothing kept for ~/code/app in the last 7 days
///     ✓ Back, 14 files. Nothing was overwritten. [0.3s]
struct UndoScreen {
    private typealias Glyph = CommandVocabulary.Glyph

    let palette: Palette
    let home: String
    var timeZone: TimeZone = .current

    var ink: Ink { Ink(palette) }

    func paint(_ text: String, _ ink: String) -> String {
        palette.colorsEnabled ? ink + text + palette.reset : text
    }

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
        if let lines = tally.lines, lines > 0 { return "\(files) · \(TryScreen.grouped(lines)) lines" }
        if tally.bytes > 0 { return "\(files) · \(UndoSize.words(tally.bytes))" }
        return files
    }

    /// The copy, the command it came before, and what rv kept.
    /// Manifest text (the person's own files, so anything running as them
    /// could have written it), safe for the terminal.
    private func plain(_ text: String) -> String { UndoText.plain(text) }

    func summary(_ manifest: UndoManifest) -> [String] {
        let head = "  \(paint(clock(manifest.createdAt), palette.muted))  \(plain(manifest.host))  \(plain(manifest.command))   "
            + paint(manifest.reason.rawValue, palette.muted)
        var lines = ["", head]
        let indent = "         "
        switch manifest.kind {
        case .skipped:
            lines.append(indent + "\(paint(Glyph.rv.rawValue, palette.heading)) rv kept no copy.")
        case .git where manifest.tally.files == 0:
            let head = manifest.git.map { plain(String($0.head.prefix(7))) } ?? ""
            lines.append(indent + "\(paint(Glyph.rv.rawValue, palette.heading)) rv kept a copy first: HEAD at \(head)")
        case .git, .files, .outside:
            lines.append(indent + "\(paint(Glyph.rv.rawValue, palette.heading)) rv kept a copy first: \(Self.amount(manifest.tally))")
        }
        lines += manifest.notes.map { indent + paint(plain($0), palette.muted) }
        lines.append("")
        return lines
    }

    func question(repository: String) -> String {
        "  Restore into \(shown(repository))?  \(paint("[y/N]", palette.muted)) "
    }

    /// `✓ Back, 14 files. Nothing was overwritten. [0.3s]`
    func restored(
        _ outcome: UndoRestoreOutcome, store: UndoStore, manifest: UndoManifest, seconds: Double? = nil
    ) -> [String] {
        switch outcome {
        case .branch(let branch):
            return [ink.doneLine("Back, on branch \(ink.name(plain(branch))). Nothing was overwritten.", seconds: seconds)]
        case .files(let restored, let left):
            let files = restored == 1 ? "1 file" : "\(TryScreen.grouped(restored)) files"
            var lines = [ink.doneLine("Back, \(files). Nothing was overwritten.", seconds: seconds)]
            if left.isEmpty == false {
                lines.append("  " + ink.detail("Already there, so left alone: \(left.map(plain).joined(separator: ", "))."))
                lines.append("  " + ink.detail("Their copy is in \(shown(store.dataDirectory(of: manifest).path))."))
            }
            return lines
        case .putBack(let files):
            return [ink.doneLine(UndoOutsideFlow.putBackWords(files), seconds: seconds)]
        }
    }

    func list(_ copies: [UndoManifest]) -> [String] {
        guard copies.isEmpty == false else { return none(repository: nil) }
        return copies.map { manifest in
            "  \(paint(clock(manifest.createdAt), palette.muted))  \(plain(manifest.host))  \(plain(manifest.command))   "
                + paint(manifest.kind == .skipped ? "no copy" : Self.amount(manifest.tally), palette.muted)
                + "   \(plain(manifest.id))"
        }
    }

    /// `◆ rv undo nothing kept for ~/code/app in the last 7 days`
    func none(repository: String?) -> [String] {
        let place = repository.map { "for \(shown($0))" } ?? "here"
        return [ink.rv("undo") + ink.detail(" nothing kept \(place) in the last 7 days")]
    }

    func needsTerminal() -> [String] {
        [
            "Restoring is the person's call, at a terminal.",
            ink.hint("", command: CommandVocabulary.Command.undo.invocation),
        ]
    }
}
