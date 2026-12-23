import Foundation
import RVDomain
import RVIsolation
import RVTheme

/// `rv box list` as text (approved 22 Dec 2026,
/// https://claude.ai/artifact/X1LFCMGJ3EQYcYY88D4Cpc). Pure.
///
///     ◆ rv box list                2 working · 1 resting · 1 needs you · 3.1 GB
///
///       ● ~/shop               claude  npm test                   41 min   1.2 GB
///       ☾ ~/api                pi      resting                    40 min   0.9 GB
///       ◐ ~/notes              claude  didn't end on Saturday, work waiting
///       ○ 2 leftovers          from rv's own tests, nothing of yours
struct BoxListView {
    var rows: [BoxRow]
    var home: String?
    var now = Date()
    var timeZone: TimeZone = .current
    /// The terminal's columns.
    var columns = 80
    /// False until what the VMs hold was read: `·` in its place.
    var memoryKnown = true
    var ink = Ink(colorOffPalette)

    private static let agentWidth = 8
    private static let timeWidth = 8
    private static let memoryWidth = 9
    /// Mark, spaces and every column but the folder's and the step's.
    private static let fixed = 4 + 2 + agentWidth + timeWidth + memoryWidth

    /// Under this the list puts each box on two lines.
    var isNarrow: Bool { columns < 76 }

    /// The columns the list uses: 78 as drawn, more for long folders.
    var width: Int {
        let room = max(24, columns - 2)
        guard isNarrow == false else { return room }
        return min(room, max(78, Self.fixed + 25 + (places.map(\.count).max() ?? 0)))
    }

    private var stepWidth: Int { min(25, max(20, width - 53)) }
    private var placeLimit: Int { isNarrow ? width - 4 : width - Self.fixed - stepWidth }
    private var places: [String] { rows.map { fullPlace($0) } }

    // MARK: Pieces

    func kind(_ row: BoxRow) -> BoxRowKind { BoxRows.kind(row, now: now) }

    /// The folder as the person types it; a running test of rv's own has
    /// no folder worth reading.
    func fullPlace(_ row: BoxRow) -> String {
        guard let folder = row.folder else { return BoxRows.leftoverName(row.leftoverFolders.count) }
        if BoxOwnTestFolder(folder) != nil { return "rv's own test" }
        return DisplayedText.field(BoxPlan.displayPath(folder, home: home))
    }

    func header() -> String {
        let kinds = rows.map(kind)
        let state: Verdict? = if kinds.contains(where: \.isBroken) { .stopped }
            else if kinds.contains(where: \.needsYou) { .watching }
            else if kinds.contains(.working) { .on }
            else { nil }
        let full = BoxRows.summary(rows, now: now, memory: memoryKnown && isNarrow == false)
        // `◆ rv box list` and two spaces.
        let right = Self.cut(full, max(8, width - 15))
        return ink.header("box list", state: state, right: right, width: width)
    }

    func mark(_ row: BoxRow, ticked: Bool = false) -> String {
        if ticked { return ink.command("◉") }
        switch kind(row) {
        case .hidden, .lostDisk, .unsure: return ink.mark(.stopped)
        case .working: return ink.mark(.live)
        case .resting: return ink.detail(BoxRestLines.mark)
        case .starting: return ink.detail("·")
        case .idle, .unfinished, .stuck, .vmOnly, .recovering: return ink.mark(.watching)
        case .leftovers: return ink.mark(.off)
        }
    }

    private func words(_ row: BoxRow, _ text: String) -> String {
        let kind = kind(row)
        if kind.isBroken { return ink.bad(text) }
        return kind.needsYou ? ink.warn(text) : ink.detail(text)
    }

    /// The folder column, the same for every row.
    private var placeWidth: Int {
        min(placeLimit, max(12, places.map(\.count).max() ?? 0))
    }

    /// The lines of one row.
    func lines(_ row: BoxRow, ticked: Bool = false) -> [String] {
        isNarrow ? narrow(row, ticked: ticked) : wide(row, ticked: ticked)
    }

    private func wide(_ row: BoxRow, ticked: Bool) -> [String] {
        let kind = kind(row)
        let place = Self.pad(Self.middle(fullPlace(row), placeWidth), placeWidth)
        let lead = "  \(mark(row, ticked: ticked)) "
        let quiet = kind == .leftovers || kind == .resting
        let start = lead + (quiet ? ink.detail(place) : place) + "  "
        let said = BoxRows.say(row, now: now, timeZone: timeZone)
        let room = width - 4 - placeWidth - 2
        guard case .box(let box) = row, kind != .lostDisk, kind != .unsure else {
            return [start + words(row, Self.cut(said, room))]
        }
        guard kind.isLive else {
            let agent = BoxRows.agent(box).map { Self.pad(Self.cut($0, Self.agentWidth - 1), Self.agentWidth) } ?? ""
            return [start + agent + words(row, Self.cut(said, room - agent.count))]
        }
        let others = box.running.isEmpty
            ? [BoxEndRender.Other(agent: BoxRows.agent(box) ?? "an agent", place: nil, seconds: nil)] : box.running
        let indent = String(repeating: " ", count: 4 + placeWidth + 2)
        return others.enumerated().map { index, other in
            let agent = Self.pad(Self.cut(DisplayedText.field(other.agent), Self.agentWidth - 1), Self.agentWidth)
            let took = kind == .resting ? restingFor(box) : other.seconds.map(BoxEndRender.duration) ?? ""
            // A long time (`1 h 20 min`) takes its room from the step.
            let time = Self.lead(took, max(Self.timeWidth, took.count + 1))
            let stepWidth = stepWidth + Self.timeWidth - time.count
            let step = Self.pad(Self.cut(kind == .resting ? said : BoxRows.step(other), stepWidth), stepWidth)
            let memory = Self.lead(index == 0 ? self.memory(box) : "", Self.memoryWidth)
            let first = index == 0 ? start : String(repeating: " ", count: 4 + placeWidth + 2)
            if (time + memory).allSatisfy({ $0 == " " }) {
                let words = step.trimmingCharacters(in: .whitespaces)
                return first + (kind == .resting ? ink.detail(agent + words) : agent + ink.detail(words))
            }
            return kind == .resting
                ? first + ink.detail(agent + step + time + memory)
                : first + agent + ink.detail(step) + time + (memoryKnown ? memory : ink.detail(memory))
        } + (BoxRows.serving(box.ports).map { [indent + ink.detail(Self.cut($0, width - indent.count))] } ?? [])
    }

    private func narrow(_ row: BoxRow, ticked: Bool) -> [String] {
        let kind = kind(row)
        let lead = "  \(mark(row, ticked: ticked)) "
        let quiet = kind == .leftovers || kind == .resting
        let said = BoxRows.say(row, now: now, timeZone: timeZone)
        guard case .box(let box) = row, kind.isLive else {
            let place = Self.middle(fullPlace(row), width - 4)
            return [lead + (quiet ? ink.detail(place) : place), "    " + words(row, Self.cut(said, width - 4))]
        }
        let time = kind == .resting ? restingFor(box) : box.running.first?.seconds.map(BoxEndRender.duration) ?? ""
        let place = Self.pad(Self.middle(fullPlace(row), width - 6 - time.count), width - 4 - time.count)
        let memory = self.memory(box)
        let agents = box.running.isEmpty
            ? [BoxEndRender.Other(agent: BoxRows.agent(box) ?? "an agent", place: nil, seconds: nil)] : box.running
        var lines = [lead + (quiet ? ink.detail(place + time) : place + time)]
        for (index, other) in agents.enumerated() {
            let held = index == 0 ? memory : ""
            let words = DisplayedText.field(other.agent) + " · " + (kind == .resting ? said : BoxRows.step(other))
            let room = width - 4 - held.count
            let shown = Self.cut(words, room - 2)
            lines.append("    " + ink.detail(held.isEmpty ? shown : Self.pad(shown, room) + held))
        }
        if let serving = BoxRows.serving(box.ports) { lines.append("    " + ink.detail(Self.cut(serving, width - 4))) }
        return lines
    }

    private func restingFor(_ box: BoxListing) -> String {
        BoxListRender.restingSince(box, now: now).map(BoxEndRender.duration) ?? ""
    }

    private func memory(_ box: BoxListing) -> String {
        guard memoryKnown else { return "·" }
        return box.memoryInUseMiB.map(BoxEndRender.memory) ?? ""
    }

    /// What opening a row shows under it.
    func details(_ row: BoxRow) -> [String] {
        let room = width - 6 - 9
        return facts(row).flatMap { label, value in
            Self.wrap(value, room).enumerated().map { index, line in
                "      " + ink.detail(Self.pad(index == 0 ? label : "", 9)) + line
            }
        }
    }

    /// A test's folder by the start of its id, which is what tells two
    /// apart; only the test's own name where the whole path has no room.
    private func testFolder(_ path: String) -> String {
        let short = path.replacing(#/([0-9A-F]{4})[0-9A-F]{4}(-[0-9A-F]{4}){3}-[0-9A-F]{12}/#) { $0.output.1 + "…" }
        guard isNarrow else { return DisplayedText.field(short) }
        let name = short.split(separator: "/").first { $0.hasPrefix("rv-containment-") }
        return DisplayedText.field(name.map(String.init) ?? short)
    }

    private func facts(_ row: BoxRow) -> [(String, String)] {
        let kind = kind(row)
        guard case .box(let box) = row else {
            if case .hidden = row {
                return [("Folder", "your files are safe, behind the dead box's disk"),
                        ("Close", "takes the disk away and shows them again")]
            }
            let folders = row.leftoverFolders
            var facts = folders.prefix(4).enumerated().map { ($0 == 0 ? "Folders" : "", testFolder($1)) }
            if folders.count > 4 { facts.append(("", "and \(folders.count - 4) more")) }
            let all = folders.count == 1 ? "it" : folders.count == 2 ? "both" : "all \(folders.count)"
            facts.append(("Close", "clears \(all). They sit in the trash for 7 days"))
            return facts
        }
        let agent = BoxRows.agent(box)
        let who = agent ?? "the agent"
        switch kind {
        case .working:
            guard box.running.isEmpty == false else {
                return [("Window", "rv can't tell which window it is in")]
            }
            return box.running.flatMap { other -> [(String, String)] in
                let place = other.place.map(DisplayedText.field) ?? "rv can't tell which"
                return [("Window", place + (other.seconds.map { ", for " + BoxEndRender.duration($0) } ?? "")),
                        ("Now", BoxRows.step(other))]
            }
        case .resting:
            let window = box.running.first?.place.map(DisplayedText.field)
            return (window.map { [("Window", $0)] } ?? [])
                + [("Now", "resting for \(restingFor(box)), uses no CPU. Any key in its window wakes it")]
        case .idle:
            return [("Window", "closed, nothing runs in it"), ("Waiting", "what \(who) changed, safe in the box"),
                    ("Close", "lands those changes in \(fullPlace(row))")]
        case .unfinished:
            return [("Folder", "as it was before the box"), ("Waiting", "what \(who) changed, safe in the box"),
                    ("Close", "lands those changes in \(fullPlace(row))")]
        case .lostDisk:
            return [("Folder", "as it was before the box"),
                    ("Waiting", (agent.map { $0 + "'s" } ?? "its") + " last changes, safe in a disk image"),
                    ("Close", "frees the folder and keeps that image")]
        case .unsure:
            return [("Folder", "rv leaves both copies as they are"), ("Next", "rv doctor says what it found")]
        case .starting: return [("Now", "starting")]
        case .stuck: return [("Now", "its start never finished"), ("Close", "stops it and lands anything in it")]
        case .vmOnly: return [("Folder", "its work is already home"), ("Close", "turns the VM off")]
        case .recovering: return [("Now", "rv is putting its work back. It takes a moment")]
        case .hidden, .leftovers: return []
        }
    }

    /// What to type next, under a list that is not open for keys.
    func next() -> [String] {
        var commands: [(String, String)] = []
        let first = rows.first { row in
            let kind = kind(row)
            return kind.needsYou && kind != .unsure
        } ?? rows.first { kind($0) == .leftovers }
        if let first {
            let folder = first.folder.map { " " + DisplayedText.field(BoxPlan.shellPath($0, home: home)) } ?? ""
            commands.append(("rv box close" + folder, BoxRows.closing(kind(first))))
        }
        if rows.contains(where: { kind($0) == .unsure }) { commands.append(("rv doctor", "says what rv found")) }
        if rows.contains(where: { kind($0) == .working }) == false {
            commands.append(("rv claude", "starts a box in this folder"))
        }
        let width = min(40, commands.map(\.0.count).max() ?? 0)
        // A command is never cut. Where one has no room beside its words,
        // the words go under all of them.
        let fits = commands.allSatisfy { 4 + max(width, $0.0.count) + 3 + $0.1.count <= columns }
        return commands.flatMap { command, words in
            fits ? ["  \(ink.hintMark) " + ink.command(Self.pad(command, width)) + "   " + ink.detail(words)]
                : ["  \(ink.hintMark) " + ink.command(command), "    " + ink.detail(words)]
        }
    }

    /// The whole list, for a person, not open for keys.
    func text(platformNote: String? = nil) -> String {
        if let platformNote {
            return ink.header("box list", right: "no boxes · " + platformNote) + "\n"
        }
        var lines = [header(), ""]
        if rows.isEmpty { lines.append("  " + ink.detail(Self.none)) }
        for row in rows { lines += self.lines(row) }
        let next = next()
        if next.isEmpty == false { lines += [""] + next }
        return lines.joined(separator: "\n") + "\n"
    }

    static let none = "No boxes. Your folders are all as you left them."

    // MARK: For agents and scripts

    /// Plain words and whole paths, no marks:
    ///
    ///     rv box list · 1 working · 1 needs you · 1.2 GB
    ///
    ///     working   /Users/you/shop   claude, 41 min, 1.2 GB
    ///     not ended /Users/you/notes  work waiting since Dec 19
    func plain(platformNote: String? = nil) -> String {
        if let platformNote { return "rv box list · no boxes · \(platformNote)\n" }
        let head = "rv box list · " + BoxRows.summary(rows, now: now, memory: true) + "\n"
        guard rows.isEmpty == false else { return head + "\nNo boxes.\n" }
        let folders = rows.compactMap(\.folder).map(DisplayedText.field)
        let folderWidth = min(60, folders.map(\.count).max() ?? 0)
        var lines = rows.map { row -> String in
            let (state, words) = plainWords(row)
            let place = row.folder.map { Self.pad(DisplayedText.field($0), folderWidth) + "  " } ?? ""
            return Self.pad(state, 9) + " " + place + words
        }
        lines.append("")
        let closable = rows.first { kind($0).needsYou && kind($0) != .unsure } ?? rows.first { $0.folder != nil && kind($0) != .unsure }
        if let folder = closable?.folder {
            lines.append("Close one: rv box close \(InitRun.shellWord(folder))")
        } else if rows.contains(where: { kind($0) == .leftovers }) {
            lines.append("Clear them: rv box close --all")
        }
        if rows.contains(where: { kind($0) == .unsure }) { lines.append("What rv found: rv doctor") }
        lines.append("As data: rv box list --robot")
        return head + "\n" + lines.joined(separator: "\n") + "\n"
    }

    /// `serves http://localhost:4173`: the whole address, for a script.
    private func served(_ box: BoxListing) -> String? {
        box.ports.isEmpty ? nil : "serves " + box.ports.map { BoxPortForward.url(port: $0) }.joined(separator: " ")
    }

    private func plainWords(_ row: BoxRow) -> (String, String) {
        guard case .box(let box) = row else {
            if case .hidden = row { return ("hidden", "its files are behind a dead box's disk") }
            return ("leftover", "\(row.leftoverFolders.count) from rv's own tests, safe to clear")
        }
        let since = BoxRows.date(box.lastActive, format: "MMM d", timeZone: timeZone)
        let held = box.memoryInUseMiB.map(BoxEndRender.memory)
        switch kind(row) {
        case .working:
            let agents = box.running.isEmpty ? ["an agent"] : box.running.map { other in
                ([DisplayedText.field(other.agent)] + [other.seconds.map(BoxEndRender.duration)].compactMap { $0 })
                    .joined(separator: ", ")
            }
            return ("working", (agents + [held, served(box)].compactMap { $0 }).joined(separator: ", "))
        case .resting:
            return ("resting", [BoxRows.agent(box) ?? "an agent", restingFor(box), held, served(box)].compactMap { $0 }
                .joined(separator: ", "))
        case .starting: return ("starting", "since \(since)")
        case .idle: return ("left open", "nothing runs in it, work waiting since \(since)")
        case .unfinished: return ("not ended", "work waiting since \(since)")
        case .stuck: return ("stuck", "never finished starting, since \(since)")
        case .vmOnly: return ("vm on", "the box ended, its VM did not" + (held.map { ", \($0)" } ?? ""))
        case .recovering: return ("restoring", "being put back now")
        case .lostDisk: return ("lost disk", "its changes are safe in a disk image")
        case .unsure, .hidden, .leftovers: return ("blocked", "rv can't tell which copy is the owner's")
        }
    }

    // MARK: Fitting

    static func pad(_ text: String, _ width: Int) -> String {
        text.count < width ? text + String(repeating: " ", count: width - text.count) : text
    }

    static func lead(_ text: String, _ width: Int) -> String {
        text.count < width ? String(repeating: " ", count: width - text.count) + text : text
    }

    /// `text` in `width`, its end cut to `…`.
    static func cut(_ text: String, _ width: Int) -> String {
        text.count <= width ? text : String(text.prefix(max(0, width - 1))) + "…"
    }

    /// `text` over lines of `width`, broken between words; a word with no
    /// room of its own, a long path, has its middle cut.
    static func wrap(_ text: String, _ width: Int) -> [String] {
        var lines: [String] = []
        for word in text.split(separator: " ").map({ middle(String($0), width) }) {
            if let last = lines.last, last.count + 1 + word.count <= width {
                lines[lines.count - 1] = last + " " + word
            } else {
                lines.append(word)
            }
        }
        return lines
    }

    /// A path in `width`, its middle cut: the last folders say the most.
    static func middle(_ text: String, _ width: Int) -> String {
        guard text.count > width, width > 4 else { return cut(text, width) }
        let tail = (width - 1) * 2 / 3
        return String(text.prefix(width - 1 - tail)) + "…" + String(text.suffix(tail))
    }
}
