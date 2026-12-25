import Foundation
import RVDomain
import RVIsolation
import RVTheme

private typealias Glyph = CommandVocabulary.Glyph

/// The words of `rv box done`, the review on the way home (v4 Contained,
/// "See what changed before it lands"; v4b, "Changes come home as a
/// review"). Numbers, not adjectives. Pure.
///
/// In rv ink: details grey, `+` green, `−` red, the time in brackets.
///
/// ```
/// ◆ rv claude finished · 4m 12s in the box
///   src/checkout/clock.ts    +38 −4
///   test/checkout.spec.ts    +22 −17
///   … 3 more
///   ◐ notes.md you changed it outside the box · yours stays
///
///   Bring 5 files home? [Y/n/pick/drop]
/// ✓ Home. 5 files, nothing left behind [0.2s]
/// ```
enum BoxDoneRender {
    /// Items listed before `… N more`.
    static let shownItems = 5
    static let trashDays = BoxTidy.trashDays

    static func review(
        _ review: BoxReview, agent: String?, now: Date, home: String?, ink: Ink = Ink(colorOffPalette)
    ) -> String {
        let time = duration(from: review.startedAt, to: now)
        var lines: [String] = []
        if review.items.isEmpty {
            lines.append(ink.rv("nothing to bring home") + ink.detail(" · \(time) in the box"))
        } else if let agent {
            lines.append(ink.rv(DisplayedText.field(agent)) + " finished" + ink.detail(" · \(time) in the box"))
        } else {
            lines.append(ink.rv("box done") + " " + changed(review) + " changed" + ink.detail(" · \(time) in the box"))
        }
        let shown = review.items.prefix(shownItems)
        let width = min(shown.map { DisplayedText.field($0.id).count }.max() ?? 0, 40)
        for item in shown {
            lines.append("  " + padded(DisplayedText.field(item.id), width) + "   " + painted(numbers(item), ink))
        }
        if review.items.count > shownItems {
            lines.append("  " + ink.detail("… \(review.items.count - shownItems) more"))
        }
        lines += review.yours.map { yoursLine($0, ink: ink) }
        lines += review.refused.map { refusedLine($0, ink: ink) }
        lines += review.checkouts.map { checkoutLine($0, ink: ink) }
        if let line = buildOutputLine(review.buildOutput) { lines.append(ink.detail(line)) }
        return lines.joined(separator: "\n") + "\n"
    }

    /// `5 files`; a review of folders alone (a mode, an empty folder)
    /// counts them.
    static func changed(_ review: BoxReview) -> String {
        review.fileCount > 0 || review.items.isEmpty
            ? count(review.fileCount, "file") : count(review.items.count, "folder")
    }

    /// `+38 −4` with the `+` green and the `−` red.
    static func painted(_ numbers: String, _ ink: Ink) -> String {
        numbers.split(separator: " ", omittingEmptySubsequences: false).map { word -> String in
            let word = String(word)
            guard word.count > 1, word.dropFirst().first?.isNumber == true else { return ink.detail(word) }
            if word.hasPrefix("+") { return ink.good(word) }
            if word.hasPrefix("−") { return ink.bad(word) }
            return ink.detail(word)
        }.joined(separator: " ")
    }

    /// `node_modules/, target/ · 2 build folders made in the box · doesn't come home`.
    static func buildOutputLine(_ folders: [String]) -> String? {
        guard folders.isEmpty == false else { return nil }
        let shown = folders.prefix(3).map { DisplayedText.field($0) + "/" }.joined(separator: ", ")
        let more = folders.count > 3 ? " +\(folders.count - 3)" : ""
        let what = folders.count == 1 ? "build output" : "\(folders.count) build folders"
        return "  \(shown)\(more) · \(what) made in the box · doesn't come home"
    }

    /// What an item changed, in numbers.
    static func numbers(_ item: BoxReviewItem) -> String {
        switch item.shape {
        case .newFolder: return "new folder · \(count(item.fileCount, "file"))"
        case .removedFolder: return "removed folder · \(count(item.fileCount, "file"))"
        case .git: return "git data · \(count(item.fileCount, "file"))"
        case .folderMode:
            let change = item.changes.first
            return "mode \(octal(change?.saved?.mode)) → \(octal(change?.box?.mode))"
        case .file: break
        }
        let lines = item.lines
        switch item.kind {
        case .added?:
            return lines.map { "new · +\(grouped($0.added))" } ?? "new"
        case .removed?:
            return lines.map { "removed · −\(grouped($0.removed))" } ?? "removed"
        default:
            guard let lines else { return "changed" }
            if lines == .zero { return "mode only" }
            return "+\(grouped(lines.added)) −\(grouped(lines.removed))"
        }
    }

    /// `◐ notes.md you changed it outside the box · yours stays`, the
    /// words grey.
    static func yoursLine(_ change: BoxPathChange, ink: Ink = Ink(colorOffPalette)) -> String {
        let folder = (change.saved ?? change.box)?.kind == .directory
        let path = DisplayedText.field(change.relative) + (folder ? "/" : "")
        let line = { (words: String) in "  \(ink.watched) \(path) " + ink.detail(words) }
        switch (folder, change.saved != nil, change.box != nil) {
        case (true, true, false):
            return line("you made it outside the box · yours stays")
        case (true, true, true):
            return line("you changed it outside the box · your folder mode stays")
        default:
            break
        }
        if change.kind == .bothKept, let beside = change.beside {
            return line("changed in the box and outside it · both kept, the box's is \(DisplayedText.field(beside))")
        }
        if change.saved == nil {
            return line("you removed it outside the box · it stays removed")
        }
        return line("you changed it outside the box · yours stays")
    }

    /// `◐ .worktrees/fix/ a git worktree · its commits come home, its
    /// uncommitted files stay in the box`.
    static func checkoutLine(_ relative: String, ink: Ink = Ink(colorOffPalette)) -> String {
        "  \(ink.watched) \(DisplayedText.field(relative))/ "
            + ink.detail("a git worktree · its commits come home, its uncommitted files stay in the box")
    }

    static func refusedLine(_ change: BoxPathChange, ink: Ink = Ink(colorOffPalette)) -> String {
        let path = DisplayedText.field(change.relative)
        let line = { (words: String) in "  \(ink.stopped) \(path) " + ink.detail(words) }
        switch change.kind {
        case .cannotComeHome(.linkLeavesProject):
            return line("a link out of the project · can't come home, kept in the trash")
        case .cannotComeHome(.unfinishedCopy):
            return line("a copy an earlier rv box done didn't finish · dropped, kept in the trash")
        default:
            return line("a FIFO, socket or device file · can't come home")
        }
    }

    /// Enter is yes: the agent's work comes home and your newer edits stay.
    /// What was typed before the question is thrown away first, so only an
    /// Enter pressed at it counts. `rv undo` is no way back from here: it
    /// rewinds turns only while the agent runs, and done runs after; `p`
    /// leaves items out and `d` drops it all (kept in the 7-day trash).
    /// Only a typed n, or no answer at all, keeps it in the box.
    /// `Bring 5 files home? [Y/n/pick/drop]`, after a blank line. The
    /// keys: Enter or y yes, p pick, d drop, n keep in the box.
    static func question(_ review: BoxReview, ink: Ink = Ink(colorOffPalette)) -> String {
        "\n  Bring \(changed(review)) home? " + ink.detail("[Y/n/pick/drop]") + " "
    }

    /// Only a typed y keeps an item; anything else leaves it out.
    static func pickQuestion(_ item: BoxReviewItem, ink: Ink = Ink(colorOffPalette)) -> String {
        "  Keep \(DisplayedText.field(item.id)) \(painted(numbers(item), ink))? " + ink.detail("[y/N]") + " "
    }

    static func keptInBox(_ ink: Ink = Ink(colorOffPalette)) -> String {
        "\(ink.watched) Kept in the box.\n" + ink.hint("Bring it home later:", command: "rv box done") + "\n"
    }

    /// The box host could not be told to wait for you.
    static func notHeld(_ ink: Ink = Ink(colorOffPalette)) -> String {
        "\(ink.watched) rv couldn't save that this box waits for you, so it may still land on its own in a few seconds.\n"
            + ink.hint("Take it back if it does:", command: "rv undo") + "\n"
    }

    static func notAsked(_ ink: Ink = Ink(colorOffPalette)) -> String {
        "\n" + ink.hint("Bring it home at your terminal:", command: "rv box done") + "\n"
    }

    static func stillRunning(_ count: Int, ink: Ink = Ink(colorOffPalette)) -> String {
        "\(ink.watched) \(count == 1 ? "An agent is" : "\(count) agents are") still running in this box.\n"
            + ink.hint("Bring it home once \(count == 1 ? "it's" : "they're") done:", command: "rv box done") + "\n"
    }

    static func blocked(_ paths: [String]) -> String {
        let first = DisplayedText.field(paths.first ?? "")
        let more = paths.count > 1 ? " (and \(paths.count - 1) more)" : ""
        return "  \(Glyph.stopped.rawValue) \(first)\(more) changed between a file and a folder, so nothing can come home yet.\n"
            + "  \(Glyph.next.rawValue) put it back as it was in the box, then: rv box done\n"
    }

    static let noBox = "\(Glyph.done.rawValue) No box is open here.\n"

    static func unreadable(_ path: String) -> String {
        "\(Glyph.stopped.rawValue) rv can't read \(DisplayedText.field(path)) to review the box, so nothing changed.\n"
            + "  \(Glyph.next.rawValue) rv doctor\n"
    }

    static let tooLarge = "\(Glyph.stopped.rawValue) This box holds more than \(grouped(BoxHomecomingScan.maxEntries)) names, too many to review, so nothing changed.\n"
        + "  \(Glyph.next.rawValue) rv box list\n"

    static let noSource = "\(Glyph.stopped.rawValue) rv can't find what this box started from, so it can't review it. Nothing changed.\n"
        + "  \(Glyph.next.rawValue) rv doctor\n"

    /// Names an app replaced outside the box: publish refuses to write
    /// over a file that is no longer the one the box started from.
    static func replaced(_ paths: [String]) -> String {
        let first = DisplayedText.field(paths.first ?? "")
        let more = paths.count > 1 ? " (and \(paths.count - 1) more)" : ""
        return "  \(Glyph.stopped.rawValue) \(first)\(more) was saved outside the box as a new file, so the box can't come home over it.\n"
            + "  \(Glyph.next.rawValue) keep yours and set the box's work aside in a disk image: rv workspace close\n"
    }

    static let changedWhileAsked = "  \(Glyph.watched.rawValue) Something changed while you chose, so here it is again.\n"

    static let keepsChanging = "  \(Glyph.watched.rawValue) Files keep changing, so it all stays in the box.\n"
        + "  \(Glyph.next.rawValue) bring it home once they settle: rv box done\n"

    static func notTheBox(_ project: String) -> String {
        "  \(Glyph.stopped.rawValue) \(DisplayedText.field(project)) isn't the box rv opened there, so rv changed nothing.\n"
            + "  \(Glyph.next.rawValue) rv workspace status\n"
    }

    /// Work a stopped `rv box done` already set aside.
    static func earlierTrash(_ entries: [BoxTrashEntry]) -> String {
        entries.map {
            "  \(Glyph.watched.rawValue) Work dropped by an earlier rv box done is in \(DisplayedText.field($0.path))\n"
        }.joined()
    }

    static func startedBeforeClose(_ count: Int, trash: BoxTrashEntry?) -> String {
        var text = "  \(Glyph.watched.rawValue) \(count == 1 ? "An agent" : "\(count) agents") started in this box while you chose, so it stays open. Your choice is made in the box.\n"
        if let trash { text += "  Dropped work is in \(DisplayedText.field(trash.path)).\n" }
        return text + "  \(Glyph.next.rawValue) bring it home once \(count == 1 ? "it's" : "they're") done: rv box done\n"
    }

    /// You edited the project outside the box while rv applied your choice:
    /// closing now would write the box over that edit.
    static func editedWhileApplying(_ paths: [String], trash: BoxTrashEntry?) -> String {
        let first = DisplayedText.field(paths.first ?? "")
        let more = paths.count > 1 ? " (and \(paths.count - 1) more)" : ""
        var text = "  \(Glyph.watched.rawValue) \(first)\(more) changed outside the box while rv brought it home, so it all stays in the box. Your choice is made in the box.\n"
        if let trash { text += "  Dropped work is in \(DisplayedText.field(trash.path)).\n" }
        return text + "  \(Glyph.next.rawValue) look again: rv box done\n"
    }

    static func applyFailed(_ path: String, trash: BoxTrashEntry?) -> String {
        var text = "  \(Glyph.stopped.rawValue) rv couldn't undo \(DisplayedText.field(path)) in the box, so nothing came home. The box is still open.\n"
        if let trash { text += "  Dropped work so far is in \(DisplayedText.field(trash.path)).\n" }
        return text + "  \(Glyph.next.rawValue) rv box done\n"
    }

    /// A refused close is the end of the box: the host put your project
    /// back as it was outside the box and kept the box's work as an image.
    static func closeRefused(
        _ refusal: BoxCloseRefusal, trash: BoxTrashEntry?, _ keeping: WorkspaceKeeping = .here
    ) -> String {
        var text = "  \(Glyph.stopped.rawValue) Nothing came home: \(refusal.reason)\n"
        let dropped = trash.map { "  Dropped work is in \(DisplayedText.field($0.path)).\n" } ?? ""
        guard let image = refusal.retainedImage.map(DisplayedText.field) else {
            return text + dropped + "  \(Glyph.next.rawValue) see where the box stands: rv workspace status\n"
        }
        if keeping == .copy {
            return text + "  The box is closed, and your project is as it was outside it. The box's work is in \(image)\n" + dropped
                + "  \(Glyph.next.rawValue) copy out what you need, then: rm -r \(image)\n"
        }
        text += "  The box is closed, and your project is as it was outside it. The box's work is in a disk image: \(image)\n"
            + "  It sits in the temporary folder, which macOS may clean, so copy out what you need soon.\n"
            + "  Once you have it: hdiutil detach the device attach printed, then rm \(image)\n"
        return text + dropped
            + "  \(Glyph.next.rawValue) copy out what you need: hdiutil attach -readonly -nobrowse \(image)\n"
    }

    /// The last line, once the box closed: `✓ Home. 5 files, nothing
    /// left behind [0.2s]`, with the time it took to apply and close.
    static func done(_ plan: BoxHomePlan, seconds: Double? = nil, ink: Ink = Ink(colorOffPalette)) -> String {
        let trash = "in the trash for \(trashDays) days"
        let beside = plan.steps.filter { if case .placeBeside = $0 { true } else { false } }.count
        let text: String
        switch (plan.keptFiles, plan.droppedFiles) {
        case (0, 0) where beside > 0:
            text = "Closed. Yours stayed, and \(count(beside, "file")) from the box \(beside == 1 ? "is" : "are") beside \(beside == 1 ? "it" : "them")"
        case (0, 0):
            text = "Closed. Your project is as you left it"
        case (0, let dropped):
            text = "Dropped. \(count(dropped, "file")) \(trash), nothing came home"
        case (let kept, 0):
            text = "Home. \(count(kept, "file")), nothing left behind"
        case (let kept, let dropped):
            text = "Home. \(count(kept, "file")), \(dropped) \(trash)"
        }
        return ink.doneLine(text, seconds: seconds) + "\n"
    }

    // MARK: Numbers

    /// `42s`, `4m 12s`, `2h 05m`, `3 days`.
    static func duration(from start: Date, to end: Date) -> String {
        let seconds = max(0, Int(end.timeIntervalSince(start)))
        let two = { (value: Int) in value < 10 ? "0\(value)" : "\(value)" }
        switch seconds {
        case ..<60: return "\(seconds)s"
        case ..<3600: return "\(seconds / 60)m \(two(seconds % 60))s"
        case ..<(48 * 3600): return "\(seconds / 3600)h \(two(seconds / 60 % 60))m"
        default: return "\(seconds / 86_400) days"
        }
    }

    /// `755`; `?` when unknown.
    static func octal(_ mode: UInt16?) -> String {
        mode.map { String($0 & 0o7777, radix: 8) } ?? "?"
    }

    static func count(_ number: Int, _ noun: String) -> String {
        "\(grouped(number)) \(noun)\(number == 1 ? "" : "s")"
    }

    /// `1,204`.
    static func grouped(_ number: Int) -> String {
        let digits = String(number)
        guard digits.count > 3 else { return digits }
        var out = ""
        for (index, digit) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { out.append(",") }
            out.append(digit)
        }
        return out
    }

    private static func padded(_ text: String, _ width: Int) -> String {
        text.count < width ? text + String(repeating: " ", count: width - text.count) : text
    }
}
