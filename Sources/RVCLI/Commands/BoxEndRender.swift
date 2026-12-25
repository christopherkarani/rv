import Foundation
import RVDomain
import RVIsolation
import RVTheme

private typealias Glyph = CommandVocabulary.Glyph

/// The words of a box's end (approved 19 Dec 2026, "Rethink how rv boxes
/// end", mockup https://claude.ai/artifact/7NyppkMJERatHaotk7V9W5). Pure.
///
/// ```
/// ✓ rv codex · changed 4 files +61 −12 · 18 min
///   landed in ~/rv_test · box stopped, 2.1 GB back · 46.6k tokens
///   rv undo takes it back · rv codex resume 01a28ba6… picks up the chat
/// ```
enum BoxEndRender {
    /// What the receipt says about one landing.
    struct Receipt: Equatable {
        /// `rv codex`; nil for `rv box done`, which says `box done`.
        var agent: String?
        var record: BoxLandingRecord
        /// The project as the person types it (`~/rv_test`).
        var place: String
        var tokens: Int?
        /// The micro-VM's memory, given back when it stopped; nil for the cage.
        var memoryMiB: Int?
        var resume: String?
        /// Agents `rv box done` stopped on the way, by name.
        var stoppedAgents: Int = 0
        /// The agent's own exit status.
        var exitStatus: Int32 = 0
        /// What the run cost (`≈ $0.42` on a plan sign-in), from the box's
        /// usage rows; nil when rv counted nothing.
        var spend: String? = nil
    }

    /// An agent that ends with an error, having changed nothing, gets ✕
    /// instead of a ✓ (build 19: Codex exited 1 after 41 s on a 401). A
    /// Ctrl-C (130) is the person's own stop, never an error.
    static func endedWithError(_ exitStatus: Int32) -> Bool { exitStatus != 0 && exitStatus != 130 }

    static func receipt(_ receipt: Receipt, ink: Ink) -> String {
        let record = receipt.record
        let who = receipt.agent.map { "rv " + DisplayedText.field($0) } ?? "box done"
        let time = duration(record.landedAt.timeIntervalSince(record.startedAt))
        let stopped = "box stopped" + (receipt.memoryMiB.map { ", \(memory($0)) back" } ?? "")
        let picksUp = receipt.resume.map { ink.command($0) + ink.detail(" picks up the chat") }
        let stays = stayingLines(record, ink: ink).map { $0 + "\n" }.joined()
        guard record.files > 0 || record.held.isEmpty == false || record.yours.isEmpty == false else {
            if endedWithError(receipt.exitStatus), receipt.agent != nil {
                return "\(ink.stopped) \(ink.name(who))" + ink.detail(" · ended with an error after \(time) · its words are above")
                    + "\n  " + ink.detail("nothing changed · \(stopped)") + "\n" + stays
            }
            let used = receipt.spend.map { " · " + $0 } ?? ""
            var text = "\(ink.done) \(ink.name(who))" + ink.detail(" · nothing changed · \(time) · \(stopped)\(used)") + "\n"
            if let picksUp { text += "  " + picksUp + "\n" }
            return text + stays
        }
        var lines = ["\(ink.done) \(ink.name(who)) · changed \(BoxDoneRender.count(record.files, "file")) "
            + BoxDoneRender.painted(lineNumbers(record), ink) + ink.detail(" · \(time)")]
        var facts = ["landed in \(receipt.place)", stopped]
        if let tokens = receipt.tokens { facts.append(self.tokens(tokens)) }
        if let spend = receipt.spend { facts.append(spend) }
        lines.append("  " + ink.detail(facts.joined(separator: " · ")))
        let agentName = receipt.agent.map(DisplayedText.field) ?? "the box"
        for path in record.yours {
            lines.append("  \(ink.watched) \(DisplayedText.field(path)) "
                + ink.detail("you changed it too · yours stays, \(agentName)'s is beside it"))
        }
        for path in record.held {
            lines.append("  \(ink.watched) \(DisplayedText.field(path)) "
                + ink.detail("\(heldWhat(path)) · held in rv's trash"))
        }
        lines += stayingLines(record, ink: ink)
        var next = [ink.command("rv undo") + ink.detail(" takes it back")]
        if let picksUp { next.append(picksUp) }
        lines.append("  " + next.joined(separator: ink.detail(" · ")))
        return lines.joined(separator: "\n") + "\n"
    }

    /// What did not come home and waits in the box: edits that never left
    /// the VM, and the uncommitted files of git worktrees the agent made.
    static func stayingLines(_ record: BoxLandingRecord, ink: Ink) -> [String] {
        let edits = record.leftInBox == true
            ? ["  \(ink.watched) " + ink.detail("some of the agent's edits are still in the box · its next start keeps them")]
            : []
        return edits + (record.checkouts ?? []).map { BoxDoneRender.checkoutLine($0, ink: ink) }
    }

    /// `+61 −12`; empty when no line counts.
    static func lineNumbers(_ record: BoxLandingRecord) -> String {
        record.linesAdded == 0 && record.linesRemoved == 0
            ? "" : "+\(BoxDoneRender.grouped(record.linesAdded)) −\(BoxDoneRender.grouped(record.linesRemoved))"
    }

    // MARK: Still here

    /// Another agent still works in the box.
    struct Other: Equatable {
        var agent: String
        /// `ttys004`, `stepped away (Ctrl-] d)`, or nil when rv can't tell.
        var place: String?
        var seconds: Double?
    }

    /// This agent exited; another still works in the box, so it stays on.
    static func stillHere(agent: String?, seconds: Double, others: [Other], resume: String?, ink: Ink) -> String {
        let who = agent.map { "rv " + DisplayedText.field($0) } ?? "box"
        var lines = ["\(ink.done) \(ink.name(who))" + ink.detail(" · \(duration(seconds)) · its work waits in the box")]
        lines += others.map { otherLine($0, verb: "is still working here", ink: ink) }
        let last = others.count == 1 ? DisplayedText.field(others[0].agent) : "the others"
        lines.append("  " + ink.detail("everything lands and the box stops when \(last) \(others.count == 1 ? "exits" : "exit")"))
        var next = [ink.detail("end it now: ") + ink.command("rv box done")]
        if let resume { next.append(ink.command(resume) + ink.detail(" picks up the chat")) }
        lines.append("  " + next.joined(separator: ink.detail(" · ")))
        return lines.joined(separator: "\n") + "\n"
    }

    /// `◐ claude is still working here · ttys004 · 41 min`.
    static func otherLine(_ other: Other, verb: String, ink: Ink, glyph: String? = nil) -> String {
        var facts: [String] = []
        if let place = other.place { facts.append(DisplayedText.field(place)) }
        if let seconds = other.seconds { facts.append(duration(seconds)) }
        let tail = facts.isEmpty ? "" : ink.detail(" · " + facts.joined(separator: " · "))
        return "\(glyph ?? ink.watched) \(DisplayedText.field(other.agent)) \(verb)" + tail
    }

    /// Ctrl-] d: the agent keeps working; nothing lands yet.
    static func steppedAway(agent: String, ink: Ink) -> String {
        let name = DisplayedText.field(agent)
        return "\(ink.watched) \(name) keeps working in its box" + ink.detail(" · stepped away") + "\n"
            + "  " + ink.detail("back to it: ") + ink.command("rv \(name)")
            + ink.detail(" · end it now: ") + ink.command("rv box done") + "\n"
    }

    // MARK: rv box done

    /// `◆ claude is still working in this box · ttys004 · 41 min`, then the
    /// question. Enter is yes.
    static func endNowQuestion(_ others: [Other], ink: Ink) -> String {
        var lines: [String] = []
        if others.isEmpty {
            lines.append("\(ink.name("◆")) An agent is still working in this box")
        } else {
            lines += others.map { otherLine($0, verb: "is still working in this box", ink: ink, glyph: ink.name("◆")) }
        }
        let them = others.count == 1 ? "it" : "them"
        return lines.joined(separator: "\n") + "\n  Stop \(them) and bring everything home? " + ink.detail("[Y/n]") + " "
    }

    static func stopping(_ others: [Other]) -> String {
        others.count == 1 ? "Stopping \(DisplayedText.field(others[0].agent))" : "Stopping \(others.count) agents"
    }

    static func stoppedStep(_ others: [Other], agent resume: String?) -> String {
        let names = others.isEmpty ? "the agent" : others.map { DisplayedText.field($0.agent) }.joined(separator: ", ")
        return "Stopped   \(names)" + (resume.map { " · its chat picks up with \($0)" } ?? "")
    }

    static func kept(_ ink: Ink) -> String {
        "\(ink.watched) Kept running." + ink.detail(" It all lands when the last agent exits.") + "\n"
    }

    static func stillStarting(_ ink: Ink) -> String {
        "\(ink.watched) An agent is still running in this box after rv asked it to stop.\n"
            + "  " + ink.detail("try again in a moment: ") + ink.command("rv box done") + "\n"
    }

    /// `rv box done --all`'s last line: a tick only when every box ended.
    static func allEnded(_ ended: Int, files: Int, memoryMiB: Int, stillOpen: Int, ink: Ink) -> String {
        var line = "\(stillOpen == 0 ? ink.done : ink.stopped) \(ended == 1 ? "1 box" : "\(ended) boxes") ended"
        if stillOpen > 0 { line += " · \(stillOpen) still open" }
        line += ink.detail(" · \(BoxDoneRender.count(files, "file")) landed")
        if memoryMiB > 0 { line += ink.detail(" · \(memory(memoryMiB)) back") }
        return line + "\n"
    }

    /// A box `rv box done --all` could not ask to end.
    static func unreachable(place: String, ink: Ink) -> String {
        "\(ink.stopped) \(place) " + ink.detail("still open: rv can't reach its helper · ") + ink.command("rv doctor") + "\n"
    }

    /// `rv box done` where the box's helper is gone.
    static func unfinished(place: String, _ keeping: WorkspaceKeeping = .here, ink: Ink) -> String {
        let next = switch keeping {
        case .volume: ink.detail("bring it back as it was: ") + ink.command("rv workspace start --workspace \(place)")
        // Nothing lands from a copy whose box was cut off.
        case .copy: ink.detail("close it, and see where its work is kept: ") + ink.command("rv box close \(place)")
        }
        return "\(ink.watched) This box's run never finished, so there is no box to end here.\n  \(next)\n"
    }

    static let busy = "\(Glyph.watched.rawValue) Another box is landing on \(SetupScreenWords.machine) right now; this one waits for it.\n"
        + "  \(Glyph.next.rawValue) rv box done\n"

    static func applyFailed(_ path: String, trash: BoxTrashEntry?) -> String {
        var text = "  \(Glyph.stopped.rawValue) rv couldn't bring \(DisplayedText.field(path)) home, so nothing landed. The box is still open.\n"
        if let trash { text += "  What rv set aside is in \(DisplayedText.field(trash.path)).\n" }
        return text + "  \(Glyph.next.rawValue) rv box done\n"
    }

    /// Where a landing that stopped partway left what it took out of the box.
    static func setAside(_ trash: BoxTrashEntry?) -> String {
        trash.map { "  What rv set aside is in \(DisplayedText.field($0.path)).\n" } ?? ""
    }

    /// `path` could not be read. Before anything was set aside, nothing changed.
    static func unreadable(_ path: String, trash: BoxTrashEntry?) -> String {
        guard let trash else { return BoxDoneRender.unreadable(path) }
        return "\(Glyph.stopped.rawValue) rv can't read \(DisplayedText.field(path)) to land the box, so it stays open.\n"
            + setAside(trash) + "  \(Glyph.next.rawValue) rv doctor\n"
    }

    /// The words for an ending that did not land. An agent still running has
    /// its own words; here only what was set aside before it started.
    static func failure(_ outcome: BoxLanding.Outcome, project: String) -> String? {
        switch outcome {
        case .landed: return nil
        case .stillRunning(_, let trash): return trash.map(setAside)
        case .busy: return busy
        case .blocked(let paths): return BoxDoneRender.blocked(paths)
        case .replaced(let names, let trash): return BoxDoneRender.replaced(names) + setAside(trash)
        case .unreadable(let path, let trash): return unreadable(path, trash: trash)
        case .tooLarge: return BoxDoneRender.tooLarge
        case .notTheBox: return BoxDoneRender.notTheBox(project)
        case .applyFailed(let path, let trash): return applyFailed(path, trash: trash)
        case .editedWhileLanding(let names, let trash): return BoxDoneRender.editedWhileApplying(names, trash: trash)
        case .closeRefused(let refusal, let trash):
            return BoxDoneRender.closeRefused(
                BoxCloseRefusal(reason: refusal.reason, retainedImage: refusal.retainedImage), trash: trash)
        }
    }

    // MARK: What's on (rv box list, bare rv)

    /// One open box and who works in it.
    struct Running: Equatable {
        var project: String
        var agents: [Other]
        /// The micro-VM's memory; nil for the cage.
        var memoryMiB: Int?
    }

    /// `~/rv_test   claude · ttys004 · 41 min   2.1 GB`, one row per box
    /// (more agents in a box take a row each under it), then how to end them.
    static func runningRows(_ boxes: [Running], home: String?, ink: Ink) -> [String] {
        guard boxes.isEmpty == false else { return [] }
        let places = boxes.map { DisplayedText.field(BoxPlan.displayPath($0.project, home: home)) }
        let width = min(places.map(\.count).max() ?? 0, 40)
        var lines: [String] = []
        for (box, place) in zip(boxes, places) {
            let padded = place.count < width ? place + String(repeating: " ", count: width - place.count) : place
            let memory = box.memoryMiB.map { "   " + ink.detail(self.memory($0)) } ?? ""
            let agents = box.agents.isEmpty
                ? [ink.detail("no agent rv can name")]
                : box.agents.map { agent in
                    DisplayedText.field(agent.agent) + ink.detail(
                        ([agent.place].compactMap { $0.map(DisplayedText.field) }
                            + [agent.seconds.map(duration)].compactMap { $0 }).map { " · " + $0 }.joined())
                }
            lines.append("  \(padded)   \(agents[0])\(memory)")
            let indent = String(repeating: " ", count: width + 5)
            lines += agents.dropFirst().map { indent + $0 }
        }
        lines.append("  " + ink.detail("end one: cd there && ") + ink.command("rv box done")
            + ink.detail(" · end all: ") + ink.command("rv box done --all"))
        return lines
    }

    /// Bare `rv`'s block: what's on, then what rv ended while you were away.
    static func bareBlock(
        running: [Running], away: [BoxLandingRecord], home: String?, timeZone: TimeZone = .current, ink: Ink
    ) -> [String] {
        var lines: [String] = []
        if running.isEmpty == false {
            lines.append(ink.name("Running"))
            lines += runningRows(running, home: home, ink: ink)
        }
        let shown = away.suffix(5)
        if shown.isEmpty == false {
            if lines.isEmpty == false { lines.append("") }
            lines.append(ink.name("While you were away"))
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = "HH:mm"
            for record in shown {
                let place = DisplayedText.field(BoxPlan.displayPath(record.project, home: home))
                if let why = record.stuck, let kept = record.keptIn {
                    lines.append("  \(ink.watched) \(place)'s box closed, and none of its work landed"
                        + ink.detail(" · \(DisplayedText.field(why))"))
                    lines.append("    " + ink.detail("it is kept in \(DisplayedText.field(BoxPlan.displayPath(kept, home: home)))"))
                    continue
                }
                if let why = record.stuck {
                    lines.append("  \(ink.watched) \(place) is still open" + ink.detail(" · \(DisplayedText.field(why))"))
                    lines.append("    " + ink.detail("look: cd there && ") + ink.command("rv box done"))
                    continue
                }
                let who = record.agent.map(DisplayedText.field) ?? "an agent"
                lines.append("  \(ink.done) \(who) in \(place) ended and rv closed its box"
                    + ink.detail(" · \(formatter.string(from: record.landedAt))"))
                var facts = [record.files == 0 ? "nothing changed" : "landed \(BoxDoneRender.count(record.files, "file"))",
                             "box stopped"]
                if record.held.isEmpty == false { facts.append("\(record.held.count) held in rv's trash") }
                lines.append("    " + ink.detail(facts.joined(separator: " · "))
                    + (record.files > 0 ? ink.detail(" · ") + ink.command("rv undo") + ink.detail(" takes it back") : ""))
                lines += stayingLines(record, ink: ink).map { "  " + $0 }
            }
        }
        return lines
    }

    // MARK: rv undo

    /// `◆ rv codex landed 4 files in ~/rv_test · 3 min ago`, the files, the question.
    static func undoQuestion(_ record: BoxLandingRecord, files: [String], place: String, now: Date, ink: Ink) -> String {
        let who = record.agent.map { "rv " + DisplayedText.field($0) } ?? "rv box done"
        var lines = [ink.name("◆ \(who)") + " landed \(BoxDoneRender.count(record.files, "file")) in \(place)"
            + ink.detail(" · \(duration(now.timeIntervalSince(record.landedAt))) ago")]
        lines += files.prefix(BoxDoneRender.shownItems).map { "  " + ink.detail(DisplayedText.field($0)) }
        if files.count > BoxDoneRender.shownItems {
            lines.append("  " + ink.detail("… \(files.count - BoxDoneRender.shownItems) more"))
        }
        return lines.joined(separator: "\n") + "\n  Put them back as they were? " + ink.detail("[Y/n]") + " "
    }

    static func undone(_ record: BoxLandingRecord, files: Int, seconds: Double, ink: Ink) -> String {
        let agent = record.agent.map(DisplayedText.field) ?? "the box"
        return ink.doneLine("Put back \(BoxDoneRender.count(files, "file")) as they were before \(agent)", seconds: seconds) + "\n"
            + "  " + ink.detail("\(agent)'s versions stay in rv's trash for \(BoxTidy.trashDays) days") + "\n"
    }

    static func undoExpired(_ ink: Ink) -> String {
        "\(ink.watched) That landing's copies are gone from rv's trash (it keeps them \(BoxTidy.trashDays) days), so nothing changed.\n"
    }

    static func undoFailed(_ path: String, ink: Ink) -> String {
        "\(ink.stopped) rv couldn't put back \(DisplayedText.field(path)); the files before it went back.\n"
            + "  " + ink.detail("the box's versions stay in rv's trash for \(BoxTidy.trashDays) days") + "\n"
    }

    /// `a box helper from an older rv was still on · stopped`.
    /// The `Tidied` row's words; nil when nothing was on.
    static func tidied(_ helpers: Int, vms: Int = 0) -> String? {
        var parts: [String] = []
        if helpers > 0 {
            parts.append(helpers == 1 ? "a box helper from an older rv" : "\(helpers) box helpers from an older rv")
        }
        if vms > 0 { parts.append(vms == 1 ? "a VM nobody was in" : "\(vms) VMs nobody was in") }
        guard parts.isEmpty == false else { return nil }
        return parts.joined(separator: " and ") + " · turned off"
    }

    // MARK: Held files

    /// `your Mac`, and `your machine` on Linux.
    static var yourMachine: String { BoxHost.here.yours }

    /// `◐ .git/hooks/pre-commit would run on your Mac at every commit`.
    static func heldQuestion(_ hold: BoxRunOnMac.Hold, ink: Ink) -> String {
        let what = hold.relative == BoxCodeReview.rulesFile ? heldWhat(hold.relative) : "would run on \(yourMachine) \(hold.when)"
        return "\(ink.watched) \(DisplayedText.field(hold.relative)) " + ink.detail(what) + "\n"
            + "  Let it in? " + ink.detail("[y/N]") + " "
    }

    /// Why a held file was held, short: rv's review rules are not run,
    /// they steer the review.
    static func heldWhat(_ relative: String) -> String {
        relative == BoxCodeReview.rulesFile ? "would change what rv review checks" : "would run on \(yourMachine)"
    }

    // MARK: Steps

    static func bringing(_ files: Int) -> String { "Bringing \(BoxDoneRender.count(files, "file")) home" }

    static func homeStep(files: Int, lines: String) -> String {
        "Home      \(BoxDoneRender.count(files, "file"))" + (lines.isEmpty ? "" : " \(lines)")
    }

    static let reading = "Reading the run"

    static func receiptStep(tokens: Int?) -> String {
        "Receipt   " + (tokens.map(self.tokens) ?? "nothing more to read")
    }

    static let stoppingBox = "Stopping the box"

    static func stoppedBoxStep(memoryMiB: Int?, lighter: Bool = false, host: BoxHost = .here) -> String {
        if lighter { return "Stopped   lighter box" }
        let wall = memoryMiB == nil && host.wall == .cage ? "cage" : "micro-VM"
        return "Stopped   \(wall), helper, box disk" + (memoryMiB.map { " · \(memory($0)) back" } ?? "")
    }

    // MARK: Numbers

    /// `6 s`, `18 min`, `3 h`, `2 h 5 min`.
    static func duration(_ seconds: Double) -> String {
        let whole = max(0, Int(seconds.rounded()))
        switch whole {
        case ..<60: return "\(whole) s"
        case ..<3600: return "\(whole / 60) min"
        default:
            let minutes = whole / 60 % 60
            return minutes == 0 ? "\(whole / 3600) h" : "\(whole / 3600) h \(minutes) min"
        }
    }

    /// `812 tokens`, `46.6k tokens`, `1.2M tokens`.
    static func tokens(_ count: Int) -> String {
        func short(_ value: Double, _ unit: String) -> String {
            let tenths = Int((value * 10).rounded())
            return (tenths % 10 == 0 ? "\(tenths / 10)" : "\(tenths / 10).\(tenths % 10)") + unit
        }
        switch count {
        case ..<1000: return "\(count) tokens"
        case ..<999_950: return short(Double(count) / 1000, "k") + " tokens"
        default: return short(Double(count) / 1_000_000, "M") + " tokens"
        }
    }

    /// Counted as Activity Monitor and `footprint` count memory (1 GB =
    /// 1,024 MB), so rv's number reads the same as the Mac's own.
    static func memory(_ mebibytes: Int) -> String {
        if mebibytes < 1_000 { return "\(mebibytes) MB" }
        let tenths = Int((Double(mebibytes) / 1_024 * 10).rounded())
        return "\(tenths / 10).\(tenths % 10) GB"
    }
}
