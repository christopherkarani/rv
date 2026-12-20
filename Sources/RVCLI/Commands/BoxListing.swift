import Foundation
import RVDomain
import RVIsolation
import RVTheme

private typealias Glyph = CommandVocabulary.Glyph

/// One box `rv box list` shows: a project whose workspace never closed.
struct BoxListing: Equatable, Sendable {
    /// Where the box stands now, from the workspace host's own records.
    enum State: String, Equatable, Sendable, Encodable {
        /// A live workspace host holds it.
        case open
        /// Its host is still mounting.
        case starting
        /// Its host died before closing; starting the project recovers it.
        case unfinished
        /// Recovery is running now.
        case recovering
        /// Recovery stopped without destroying either copy of the work.
        case blocked
        /// No box record, but its micro-VM is still on (an older rv left
        /// its `rv-microvm hold` running after the box ended).
        case vmOnly = "vm-left-on"
    }

    var project: String
    /// The workspace session, to match runtime records.
    var workspace: UUID
    var state: State
    /// The newest lifecycle event's time.
    var lastActive: Date
    /// `cage` and/or `vm`, from the runtimes started in this workspace.
    var walls: [String] = []
    /// The agents in its shared VM now (``BoxSeatRoster``), seat by seat.
    var agents: [BoxSeatRoster.Seat] = []
    /// Who works in it now, as the agents' own `rv` and the VM name them.
    var running: [BoxEndRender.Other] = []
    /// Agents its host runs now; nil when rv could not ask (it then
    /// counts as working: nothing is closed over an agent).
    var runningNow: Int? = nil
    /// Its micro-VM's holds still running, and the memory its VM really
    /// holds on the Mac (nil when unknown; never the allowance).
    var holds: [Int32] = []
    var memoryInUseMiB: Int? = nil
    /// When its VM began resting (``BoxRest``); nil while awake.
    var restingSince: Date? = nil
}

/// An rv image mounted over a folder with no box behind it: a host died
/// mid-start, and the folder's own files are hidden under the mount.
struct StrandedBoxMount: Equatable, Sendable {
    var folder: String
    var device: String
    /// The next start detaches it and puts the folder back (an orphan
    /// marker names it); otherwise it needs a hand detach.
    var restoresOnStart: Bool
}

/// `rv box list`: every box, any strength. Pure; `BoxListCommand` reads
/// the workspace and runtime logs.
enum BoxListRender {
    /// The wall words of the runtimes started in `workspace`, cage first.
    /// A macOS VM records as `microvm` too, so both VMs read `vm`.
    static func walls(for workspace: UUID, runtimes: [(workspace: UUID?, backend: String)]) -> [String] {
        let backends = Set(runtimes.filter { $0.workspace == workspace }.map(\.backend))
        var words: [String] = []
        if backends.contains(RuntimeIsolationBackend.seatbelt.rawValue)
            || backends.contains(RuntimeIsolationBackend.landlock.rawValue)
        {
            words.append("cage")
        }
        if backends.contains(RuntimeIsolationBackend.microvm.rawValue) { words.append("vm") }
        return words
    }

    /// `platformNote` replaces the next step when boxes cannot start here.
    ///
    ///      rv   box list       4 boxes · 1 running · 3 didn't end · 2.2 GB in use
    ///
    ///         ~/rv_test        claude · ttys004 · 41 min               1.0 GB
    ///       ◐ ~/qa-pi-4        pi · its window closed · Dec 19         1.2 GB
    ///       ◐ ~/qa-pi-3        didn't end · Dec 19 · work waiting
    ///       + 1 test box in a temp folder
    ///
    ///     > Close boxes: rv box close · one: rv box close ~/qa-pi-4 · all: rv box close --all
    ///
    /// With a resting box (``BoxRest``), the approved 19 Dec look:
    ///
    ///      rv   box list       3 boxes · 1 working · 2 resting · 3.4 GB
    ///         ~/api       claude · working · 12 min    1.2 GB
    ///       ☾ ~/qa-mcp    pi · resting 40 min          1.2 GB      (dim)
    ///
    ///       resting boxes use no CPU · any key in their tab wakes them
    static func text(
        _ boxes: [BoxListing], home: String?, platformNote: String? = nil, timeZone: TimeZone = .current,
        stranded: [StrandedBoxMount] = [], now: Date = Date(), ink: Ink = Ink(colorOffPalette)
    ) -> String {
        guard boxes.isEmpty == false else {
            var head = ink.header("box list", right: (["no boxes"] + [platformNote].compactMap { $0 }).joined(separator: " · ")) + "\n"
            if platformNote == nil, stranded.isEmpty {
                head += "\n" + ink.hint("Nothing here yet. Start one:", command: "rv box claude") + "\n"
            }
            return head + strandedLines(stranded, home: home)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "MMM d"
        let sorted = boxes.sorted { order(kind($0, now: now)) < order(kind($1, now: now))
            || (order(kind($0, now: now)) == order(kind($1, now: now)) && $0.lastActive > $1.lastActive) }
        let shown = sorted.filter { isTestBox($0, now: now) == false }
        let tests = sorted.count - shown.count
        let places = shown.map { DisplayedText.field(BoxPlan.displayPath($0.project, home: home)) }
        let width = min(places.map(\.count).max() ?? 0, 40)
        let resting = shown.filter { isResting($0, now: now) }.count
        let working = shown.filter { kind($0, now: now) == .working }.count - resting
        let unended = shown.filter { kind($0, now: now).didNotEnd && kind($0, now: now) != .vmOnly }.count
        let memory = shown.compactMap(memoryMiB).reduce(0, +)
        var head = [shown.isEmpty ? "\(tests) test \(tests == 1 ? "box" : "boxes")" : count(shown.count, "box")]
        if resting > 0 {
            if working > 0 { head.append("\(working) working") }
            head.append("\(resting) \(BoxRestLines.word)")
        } else if working > 0 {
            head.append("\(working) running")
        }
        if unended > 0 { head.append("\(unended) didn't end") }
        // Every VM still on, whether its box ended or not, is counted here.
        let vmsOn = shown.filter { vmOn($0) && kind($0, now: now) != .working }.count
        if vmsOn > 0 { head.append(vmsOn == 1 ? "1 VM on" : "\(vmsOn) VMs on") }
        if memory > 0 { head.append(BoxEndRender.memory(memory) + " in use") }
        var lines = [ink.header("box list", right: head.joined(separator: " · ")), ""]
        for (box, place) in zip(shown, places) {
            let padded = place.count < width ? place + String(repeating: " ", count: width - place.count) : place
            if let since = restingSince(box, now: now) {
                // A resting box is dim, mark and all.
                let agent = box.running.first?.agent ?? box.agents.first?.agent
                let words = [agent.map(DisplayedText.field), "\(BoxRestLines.word) \(BoxEndRender.duration(since))"]
                    .compactMap { $0 }.joined(separator: " · ")
                let memory = memoryMiB(box).map { "   " + BoxEndRender.memory($0) } ?? ""
                lines.append("  " + ink.detail("\(BoxRestLines.mark) \(padded)   \(words)\(memory)"))
                continue
            }
            var facts = self.facts(box, kind: kind(box, now: now), date: formatter.string(from: box.lastActive), ink: ink)
            if resting > 0, kind(box, now: now) == .working {
                facts = workingFacts(box, ink: ink)
            }
            let memory = memoryMiB(box).map { "   " + ink.detail(BoxEndRender.memory($0)) } ?? ""
            lines.append("  \(paintedMark(kind(box, now: now), ink: ink)) \(padded)   \(facts[0])\(memory)")
            let indent = String(repeating: " ", count: width + 7)
            lines += facts.dropFirst().map { indent + $0 }
        }
        if tests > 0 {
            lines.append("  " + ink.detail("+ \(tests) test \(tests == 1 ? "box" : "boxes") in a temp folder"))
        }
        lines.append("")
        if let platformNote {
            lines.append("  " + ink.detail(platformNote))
        } else if resting > 0 {
            lines.append("  " + ink.detail(BoxRestLines.hint))
        } else {
            let example = shown.first { kind($0, now: now) != .working } ?? shown.first
            var hint = ink.hint("Close boxes:", command: "rv box close")
            if let example {
                hint += ink.detail(" · one: rv box close \(BoxPlan.shellPath(example.project, home: home))")
            }
            hint += ink.detail(" · all: rv box close --all")
            lines.append(hint)
        }
        return lines.joined(separator: "\n") + "\n" + strandedLines(stranded, home: home)
    }

    private static func strandedLines(_ stranded: [StrandedBoxMount], home: String?) -> String {
        stranded.isEmpty ? "" : strandedRows(stranded, home: home).joined(separator: "\n") + "\n"
    }

    /// Seconds a box with agents has rested; nil when it is awake.
    static func restingSince(_ box: BoxListing, now: Date) -> Double? {
        guard kind(box, now: now) == .working, let since = box.restingSince else { return nil }
        return max(0, now.timeIntervalSince(since))
    }

    static func isResting(_ box: BoxListing, now: Date) -> Bool { restingSince(box, now: now) != nil }

    /// A working row beside resting ones: `claude · working · 12 min`.
    static func workingFacts(_ box: BoxListing, ink: Ink) -> [String] {
        guard box.running.isEmpty == false else { return [ink.detail("an agent rv can't name")] }
        return box.running.map { other in
            DisplayedText.field(other.agent)
                + ink.detail(" · working" + (other.seconds.map { " · " + BoxEndRender.duration($0) } ?? ""))
        }
    }

    /// What a box is doing, as the list and the close picker say it.
    enum Kind: Equatable {
        /// An agent works in it now.
        case working
        /// Its host is up but nothing runs: an older rv left it on.
        case idle
        /// Its host died; its work waits for the next start or a close.
        case unfinished
        /// Its host is mounting, and only just began.
        case starting
        /// Its host has been mounting for longer than any start takes.
        case stuck
        case recovering
        case blocked
        /// The box ended; its micro-VM did not.
        case vmOnly

        var didNotEnd: Bool { self == .idle || self == .unfinished || self == .stuck || self == .vmOnly }
    }

    /// A start past this is stuck, not slow.
    static let stuckAfter: TimeInterval = 180

    static func kind(_ box: BoxListing, now: Date) -> Kind {
        switch box.state {
        case .open: box.runningNow == 0 ? .idle : .working
        case .starting: now.timeIntervalSince(box.lastActive) > stuckAfter ? .stuck : .starting
        case .unfinished: .unfinished
        case .recovering: .recovering
        case .blocked: .blocked
        case .vmOnly: .vmOnly
        }
    }

    private static func order(_ kind: Kind) -> Int {
        switch kind {
        case .working: 0
        case .starting: 1
        case .idle: 2
        case .unfinished: 3
        case .stuck: 4
        case .vmOnly: 5
        case .recovering: 6
        case .blocked: 7
        }
    }

    /// A box over a temp folder (a test run's) that nothing works in:
    /// one line for all of them.
    /// A blocked one keeps its own row: it needs rv doctor.
    static func isTestBox(_ box: BoxListing, now: Date) -> Bool {
        let kind = kind(box, now: now)
        return isTempFolder(box.project) && kind != .working && kind != .blocked
    }

    static func isTempFolder(_ path: String) -> Bool {
        ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/"].contains { path.hasPrefix($0) }
    }

    /// What the box's VM really holds on the Mac; nil when unknown.
    static func memoryMiB(_ box: BoxListing) -> Int? { box.memoryInUseMiB }

    /// Whether the box's micro-VM is on.
    static func vmOn(_ box: BoxListing) -> Bool {
        box.holds.isEmpty == false || box.memoryInUseMiB != nil || (box.state == .open && box.walls.contains("vm"))
    }

    /// The row's words, then one line for each further agent.
    static func facts(_ box: BoxListing, kind: Kind, date: String, ink: Ink) -> [String] {
        func agent(_ other: BoxEndRender.Other) -> String {
            DisplayedText.field(other.agent) + ink.detail(
                ([other.place.map(DisplayedText.field)].compactMap { $0 }
                    + [other.seconds.map(BoxEndRender.duration)].compactMap { $0 }).map { " · " + $0 }.joined())
        }
        let named = box.running.first?.agent ?? box.agents.first?.agent
        switch kind {
        case .working:
            return box.running.isEmpty ? [ink.detail("an agent rv can't name")] : box.running.map(agent)
        case .idle:
            if let named { return [DisplayedText.field(named) + ink.detail(" · its window closed · \(date)")] }
            return [ink.detail("nothing running · \(date)")]
        case .unfinished:
            return [ink.detail("didn't end · \(date) · work waiting" + (box.holds.isEmpty ? "" : " · VM still on"))]
        case .starting: return [ink.detail("starting")]
        case .stuck: return [ink.detail("stuck starting · \(date)")]
        case .vmOnly: return [ink.detail("ended · its VM is still on")]
        case .recovering: return [ink.detail("recovering · \(date)")]
        case .blocked: return [ink.detail("blocked · \(date) · ") + ink.command("rv doctor")]
        }
    }

    /// `mark(kind)` in its colour: `◐` amber, `✕` red.
    static func paintedMark(_ kind: Kind, ink: Ink) -> String {
        switch kind {
        case .working, .starting: ink.detail(mark(kind))
        case .idle, .unfinished, .stuck, .recovering, .vmOnly: ink.mark(.watching)
        case .blocked: ink.mark(.stopped)
        }
    }

    static func mark(_ kind: Kind) -> String {
        switch kind {
        case .working: " "
        case .starting: "·"
        case .idle, .unfinished, .stuck, .recovering, .vmOnly: Glyph.watched.rawValue
        case .blocked: Glyph.stopped.rawValue
        }
    }

    private static func count(_ n: Int, _ noun: String) -> String {
        n == 1 ? "1 \(noun)" : "\(n) \(noun == "box" ? "boxes" : noun + "s")"
    }

    /// Loud on purpose: nothing else on the machine says the folder is hidden.
    static func strandedRows(_ mounts: [StrandedBoxMount], home: String?) -> [String] {
        mounts.sorted { $0.folder < $1.folder }.map { mount in
            let place = DisplayedText.field(BoxPlan.displayPath(mount.folder, home: home))
            let next = mount.restoresOnStart
                ? "rv workspace start --workspace \(BoxPlan.shellPath(mount.folder, home: home))"
                : "hdiutil detach \(mount.device)"
            return "  \(Glyph.stopped.rawValue) \(place)   stranded mount · files hidden · \(next)"
        }
    }

    struct Row: Encodable, Equatable {
        let project: String
        let state: BoxListing.State
        let walls: [String]
        let lastActive: Date
        let agents: [BoxSeatRoster.Seat]
        /// The memory its micro-VM holds while still on; nil when off.
        var vmMemoryMiB: Int? = nil

        enum CodingKeys: String, CodingKey {
            case project, state, walls, agents
            case lastActive = "last_active"
            case vmMemoryMiB = "vm_memory_mib"
        }

        /// `agents` only for a box with agents in it: rv.boxes.v1 rows
        /// without one read as before.
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(project, forKey: .project)
            try container.encode(state, forKey: .state)
            try container.encode(walls, forKey: .walls)
            try container.encode(lastActive, forKey: .lastActive)
            if !agents.isEmpty { try container.encode(agents, forKey: .agents) }
            if let vmMemoryMiB { try container.encode(vmMemoryMiB, forKey: .vmMemoryMiB) }
        }
    }

    struct StrandedRow: Encodable, Equatable {
        let folder: String
        let device: String
        let restoresOnStart: Bool

        enum CodingKeys: String, CodingKey {
            case folder, device
            case restoresOnStart = "restores_on_start"
        }
    }

    struct Document: Encodable, Equatable {
        let schema = "rv.boxes.v1"
        let boxes: [Row]
        var stranded: [StrandedRow] = []

        enum CodingKeys: String, CodingKey {
            case schema, boxes
            case stranded = "stranded_mounts"
        }

        /// `stranded_mounts` only when there is one: rv.boxes.v1 reads as before.
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(schema, forKey: .schema)
            try container.encode(boxes, forKey: .boxes)
            if !stranded.isEmpty { try container.encode(stranded, forKey: .stranded) }
        }
    }

    static func document(_ boxes: [BoxListing], stranded: [StrandedBoxMount] = []) -> Document {
        Document(
            boxes: boxes.sorted { $0.lastActive > $1.lastActive }.map {
                Row(project: $0.project, state: $0.state, walls: $0.walls, lastActive: $0.lastActive, agents: $0.agents,
                    vmMemoryMiB: BoxListRender.memoryMiB($0))
            },
            stranded: stranded.sorted { $0.folder < $1.folder }.map {
                StrandedRow(folder: $0.folder, device: $0.device, restoresOnStart: $0.restoresOnStart)
            }
        )
    }
}
