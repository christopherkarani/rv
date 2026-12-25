import Foundation
import RVDomain
import RVIsolation
import RVTheme

private typealias Glyph = CommandVocabulary.Glyph

/// `rv box close [<folder> | --all]` (approved 19 Dec 2026, scene 11 of
/// https://claude.ai/artifact/7NyppkMJERatHaotk7V9W5): end boxes now, by
/// folder, all of them, or picked at the terminal. Each one's work lands
/// as at any end (`rv undo` in the folder takes it back) and it stops.
enum BoxCloseRequest: Equatable, Sendable {
    /// No folder: pick at the terminal.
    case pick
    case all
    case folder(String)

    static func parse(_ words: [String]) -> Result<BoxCloseRequest, BoxRefusal> {
        let words = words.filter { $0 != "--help" && $0 != "-h" }
        if words.contains("--all") {
            guard words == ["--all"] else {
                return .failure(BoxRefusal(
                    why: "rv box close --all takes no folder.", fix: "rv box close --all", exitCode: 64))
            }
            return .success(.all)
        }
        if let flag = words.first(where: { $0.hasPrefix("-") }) {
            return .failure(BoxRefusal(
                why: "rv box close has no \(DisplayedText.field(flag)) option.", fix: "rv box close", exitCode: 64))
        }
        switch words.count {
        case 0: return .success(.pick)
        case 1:
            guard words[0].isEmpty == false, words[0].contains("\0") == false else {
                return .failure(BoxRefusal(why: "That folder is unusable.", fix: "rv box list", exitCode: 64))
            }
            return .success(.folder(words[0]))
        default:
            return .failure(BoxRefusal(
                why: "rv box close takes one folder.", fix: "rv box close, then pick them", exitCode: 64))
        }
    }
}

/// One row of the close picker: a box, or every test box in one row.
struct BoxCloseChoice: Equatable, Sendable {
    /// The boxes the row closes (several for the test-box row).
    var boxes: [BoxListing]
    var place: String
    var detail: String
    var working: Bool
    /// Ticked when the picker opens: boxes that didn't end and test boxes.
    var ticked: Bool
}

/// The picker's state: which row the cursor is on and which are ticked.
/// Pure; `BoxCloseRun` reads the keys and draws it.
struct BoxClosePick: Equatable, Sendable {
    enum Key: Equatable, Sendable { case up, down, toggle, all, enter, cancel, other }
    enum Step: Equatable, Sendable { case again, close, cancel }

    var choices: [BoxCloseChoice]
    var cursor = 0
    var picked: Set<Int>

    /// The boxes that didn't end and the test boxes start ticked; a box an
    /// agent works in, or one starting now, never does.
    init(choices: [BoxCloseChoice]) {
        self.choices = choices
        picked = Set(choices.indices.filter { choices[$0].ticked })
    }

    mutating func press(_ key: Key) -> Step {
        guard choices.isEmpty == false else { return .cancel }
        switch key {
        case .up: cursor = (cursor + choices.count - 1) % choices.count
        case .down: cursor = (cursor + 1) % choices.count
        case .toggle:
            if picked.remove(cursor) == nil { picked.insert(cursor) }
        case .all:
            picked = picked.count == choices.count ? [] : Set(choices.indices)
        case .enter: return picked.isEmpty ? .cancel : .close
        case .cancel: return .cancel
        case .other: break
        }
        return .again
    }

    var pickedBoxes: [BoxListing] {
        picked.sorted().flatMap { choices[$0].boxes }
    }
}

enum BoxCloseRender {
    /// The picker's rows, in the list's order; blocked and recovering
    /// boxes are rv doctor's, not the picker's.
    static func choices(_ boxes: [BoxListing], home: String?, now: Date) -> [BoxCloseChoice] {
        let sorted = boxes.sorted { $0.lastActive > $1.lastActive }
        let closable = sorted.filter {
            let kind = BoxListRender.kind($0, now: now)
            return kind != .blocked && kind != .recovering
        }
        let tests = closable.filter { BoxListRender.isTestBox($0, now: now) }
        let rest = closable.filter { BoxListRender.isTestBox($0, now: now) == false }
            .sorted { rank($0, now: now) < rank($1, now: now) }
        let width = min(max(rest.map { place($0, home: home).count }.max() ?? 0, tests.isEmpty ? 0 : testPlace(tests.count).count), 40)
        var choices = rest.map { box in
            let kind = BoxListRender.kind(box, now: now)
            return BoxCloseChoice(
                boxes: [box], place: pad(place(box, home: home), width), detail: detail(box, now: now),
                working: kind == .working, ticked: kind.didNotEnd)
        }
        if tests.isEmpty == false {
            let stuck = tests.allSatisfy { BoxListRender.kind($0, now: now) == .stuck }
            choices.append(BoxCloseChoice(
                boxes: tests, place: pad(testPlace(tests.count), width),
                detail: "temp folder" + (stuck ? " · stuck starting" : ""), working: false, ticked: true))
        }
        return choices
    }

    private static func rank(_ box: BoxListing, now: Date) -> Int {
        BoxListRender.kind(box, now: now) == .working ? 1 : 0
    }

    static func place(_ box: BoxListing, home: String?) -> String {
        DisplayedText.field(BoxPlan.displayPath(box.project, home: home))
    }

    static func testPlace(_ count: Int) -> String {
        count == 1 ? "test box" : "\(count) test boxes"
    }

    static func pad(_ text: String, _ width: Int) -> String {
        text.count < width ? text + String(repeating: " ", count: width - text.count) : text
    }

    /// `pi · its window closed`, `didn't end · work waiting`, `claude working · 41 min`.
    static func detail(_ box: BoxListing, now: Date) -> String {
        let named = (box.running.first?.agent ?? box.agents.first?.agent).map(DisplayedText.field)
        switch BoxListRender.kind(box, now: now) {
        case .working:
            let agent = box.running.first
            return (agent.map { DisplayedText.field($0.agent) } ?? "an agent") + " working"
                + (agent?.seconds.map { " · " + BoxEndRender.duration($0) } ?? "")
        case .idle: return named.map { "\($0) · its window closed" } ?? "nothing running"
        case .unfinished: return "didn't end · work waiting" + (box.holds.isEmpty ? "" : " · VM on")
        case .vmOnly: return "ended · its VM is still on"
        case .starting: return "starting now"
        case .stuck: return "stuck starting"
        case .recovering: return "recovering"
        case .blocked: return "blocked"
        }
    }

    /// `  Close which boxes? space picks · enter closes · a all`.
    static func question(ink: Ink) -> String {
        "  " + ink.name("Close which boxes?") + " " + ink.detail("space picks · enter closes · a all")
    }

    /// `  ◉ ~/qa-pi-4      pi · its window closed`, the cursor's folder in blue.
    static func row(_ choice: BoxCloseChoice, picked: Bool, cursor: Bool, ink: Ink) -> String {
        let mark = picked ? ink.good("◉") : "◯"
        let place = cursor ? ink.command(choice.place) : choice.place
        return "  \(mark) \(place) " + ink.detail(choice.detail)
    }

    static func picker(_ pick: BoxClosePick, ink: Ink) -> [String] {
        [question(ink: ink)] + pick.choices.indices.map {
            row(pick.choices[$0], picked: pick.picked.contains($0), cursor: $0 == pick.cursor, ink: ink)
        }
    }

    /// How one box's close came out.
    enum Outcome: Equatable, Sendable {
        /// Its work landed (`files`, 0 for nothing changed) and it stopped;
        /// `stopped` names the agents rv ended first, and `kept` where the
        /// work is that a helper which died never landed.
        case landed(files: Int, stopped: [String], memoryMiB: Int?, kept: [String] = [])
        /// A test box with nothing to land: its helper stopped.
        case cleared
        /// It is still on; the words say why and what to do.
        case failed(String)
    }

    /// The ✓ row's words: `pi stopped · 3 files landed`, `nothing changed`, `cleared`.
    static func doneDetail(_ outcome: Outcome) -> String? {
        switch outcome {
        case .landed(let files, let stopped, _, let kept):
            let nothing = kept.isEmpty ? "nothing changed" : "its work did not land"
            let landed = files == 0 ? nothing : "\(BoxDoneRender.count(files, "file")) landed"
            let who = stopped.map(DisplayedText.field)
            return who.isEmpty ? landed : (who.joined(separator: ", ") + " stopped · " + landed)
        case .cleared: return "cleared"
        case .failed: return nil
        }
    }

    /// `✓ 4 boxes closed · 5 files landed · 2.1 GB back`, then where undo
    /// is and the boxes left running; `✕` lines for any still on.
    static func summary(
        _ results: [(place: String, outcome: Outcome)], keptRunning: [String], home: String? = nil, ink: Ink
    ) -> String {
        var closed = 0, files = 0, memory = 0
        var failures: [String] = [], keptWork: [String] = []
        for result in results {
            switch result.outcome {
            case .landed(let landed, _, let mebibytes, let kept):
                closed += 1
                keptWork += kept.map {
                    "\(ink.watched) \(result.place)  "
                        + ink.detail("was cut off, so its work is kept in \(DisplayedText.field(BoxPlan.displayPath($0, home: home)))")
                }
                files += landed
                memory += mebibytes ?? 0
            case .cleared:
                closed += 1
            case .failed(let why):
                failures.append("\(ink.stopped) \(result.place)  " + ink.detail(why))
            }
        }
        var lines: [String] = []
        if closed > 0 {
            var head = "\(ink.done) " + ink.name(closed == 1 ? "1 box closed" : "\(closed) boxes closed")
            head += ink.detail(" · \(BoxDoneRender.count(files, "file")) landed")
            if memory > 0 { head += ink.detail(" · \(BoxEndRender.memory(memory)) back") }
            lines.append(head)
            var under: [String] = []
            if files > 0 { under.append("rv undo in a folder takes its landing back") }
            if keptRunning.isEmpty == false {
                under.append(keptRunning.joined(separator: ", ") + (keptRunning.count == 1 ? " keeps running" : " keep running"))
            }
            if under.isEmpty == false { lines.append("  " + ink.detail(under.joined(separator: " · "))) }
        }
        lines += keptWork + failures
        return lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
    }

    /// No terminal to pick at: what to type instead.
    static func sayWhich(ink: Ink) -> String {
        "  " + ink.detail("say which: ") + ink.command("rv box close ~/folder") + ink.detail(" · or all: ")
            + ink.command("rv box close --all") + "\n"
    }

    static func noBoxAt(_ place: String, ink: Ink) -> String {
        "\(ink.done) No box is on over \(DisplayedText.field(place)).\n  " + ink.detail("see them all: ")
            + ink.command("rv box list") + "\n"
    }

    static func notClosable(_ place: String, kind: BoxListRender.Kind, ink: Ink) -> String {
        let why = kind == .blocked ? "its recovery is blocked" : "it is recovering now"
        return "\(ink.stopped) \(DisplayedText.field(place)) can't close: \(why)\n  " + ink.detail("next: ")
            + ink.command("rv doctor") + "\n"
    }
}
