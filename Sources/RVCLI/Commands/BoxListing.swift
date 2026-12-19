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
    static func text(
        _ boxes: [BoxListing], home: String?, platformNote: String? = nil, timeZone: TimeZone = .current,
        stranded: [StrandedBoxMount] = []
    ) -> String {
        guard stranded.isEmpty else {
            let listed = text(boxes, home: home, platformNote: platformNote, timeZone: timeZone)
            let head = boxes.isEmpty ? String(listed.prefix { $0 != "\n" }) + "\n" : listed
            return head + strandedRows(stranded, home: home).joined(separator: "\n") + "\n"
        }
        guard boxes.isEmpty == false else {
            if let platformNote { return "\(Glyph.rv.rawValue) rv · no boxes · \(platformNote)\n" }
            return "\(Glyph.rv.rawValue) rv · no boxes\n  \(Glyph.next.rawValue) rv box claude\n"
        }
        let sorted = boxes.sorted { $0.lastActive > $1.lastActive }
        // Open boxes: what runs in each, its memory, and how to end it.
        // Boxes in any other state keep their own rows under them.
        let open = sorted.filter { $0.state == .open }
        let rest = sorted.filter { $0.state != .open }
        if platformNote == nil, open.isEmpty == false {
            let running = open.map {
                BoxEndRender.Running(project: $0.project, agents: $0.running,
                                     memoryMiB: $0.walls.contains("vm") ? BoxEndRender.vmMemoryMiB : nil)
            }
            let ink = Ink(colorOffPalette)
            let head = ([BoxEndRender.runningHeader(running, ink: ink)]
                + BoxEndRender.runningRows(running, home: home, ink: ink)).joined(separator: "\n") + "\n"
            guard rest.isEmpty == false else { return head }
            let others = text(rest, home: home, platformNote: nil, timeZone: timeZone)
            return head + others.split(separator: "\n", omittingEmptySubsequences: false).dropFirst().joined(separator: "\n")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "MMM d"
        let places = sorted.map { DisplayedText.field(BoxPlan.displayPath($0.project, home: home)) }
        let width = min(places.map(\.count).max() ?? 0, 40)
        var lines = ["\(Glyph.rv.rawValue) rv · \(boxes.count) \(boxes.count == 1 ? "box" : "boxes")"]
        for (box, place) in zip(sorted, places) {
            let padded = place.count < width ? place + String(repeating: " ", count: width - place.count) : place
            var facts = [word(box.state)]
            facts += box.walls
            facts.append(formatter.string(from: box.lastActive))
            if let next = next(box, home: home) { facts.append(next) }
            lines.append("  \(mark(box.state)) \(padded)   \(facts.joined(separator: " · "))")
            lines += BoxSeatText.agentRows(box.agents)
        }
        return lines.joined(separator: "\n") + "\n"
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

    static func mark(_ state: BoxListing.State) -> String {
        switch state {
        case .open: Glyph.done.rawValue
        case .starting: "·"
        case .unfinished, .recovering: Glyph.watched.rawValue
        case .blocked: Glyph.stopped.rawValue
        }
    }

    static func word(_ state: BoxListing.State) -> String {
        switch state {
        case .open: "open"
        case .starting: "starting"
        case .unfinished: "never finished"
        case .recovering: "recovering"
        case .blocked: "blocked"
        }
    }

    /// The one command for a box that needs one. Starting the project
    /// recovers an unfinished box; status explains the others.
    static func next(_ box: BoxListing, home: String?) -> String? {
        let place = BoxPlan.shellPath(box.project, home: home)
        switch box.state {
        case .open, .starting: return nil
        case .unfinished: return "rv workspace start --workspace \(place)"
        case .recovering, .blocked: return "rv workspace status --workspace \(place)"
        }
    }

    struct Row: Encodable, Equatable {
        let project: String
        let state: BoxListing.State
        let walls: [String]
        let lastActive: Date
        let agents: [BoxSeatRoster.Seat]

        enum CodingKeys: String, CodingKey {
            case project, state, walls, agents
            case lastActive = "last_active"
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
                Row(project: $0.project, state: $0.state, walls: $0.walls, lastActive: $0.lastActive, agents: $0.agents)
            },
            stranded: stranded.sorted { $0.folder < $1.folder }.map {
                StrandedRow(folder: $0.folder, device: $0.device, restoresOnStart: $0.restoresOnStart)
            }
        )
    }
}
