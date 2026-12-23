import Foundation
import RVDomain
import RVIsolation

/// One line of `rv box list`: every row the list shows comes from here, so
/// its count is always the number of lines.
enum BoxRow: Equatable, Sendable, Identifiable {
    /// The person's files, hidden behind a dead box's disk.
    case hidden(StrandedBoxMount)
    case box(BoxListing)
    /// Everything rv's own tests left behind, in one line.
    case leftovers(boxes: [BoxListing], mounts: [StrandedBoxMount])

    var id: String {
        switch self {
        case .hidden(let mount): mount.folder
        case .box(let box): box.project
        case .leftovers: "rv's own tests"
        }
    }

    /// The folder it is about; nil for the leftovers line.
    var folder: String? {
        switch self {
        case .hidden(let mount): mount.folder
        case .box(let box): box.project
        case .leftovers: nil
        }
    }

    /// Every folder of the leftovers line, sorted.
    var leftoverFolders: [String] {
        guard case .leftovers(let boxes, let mounts) = self else { return [] }
        return Set(boxes.map(\.project) + mounts.map(\.folder)).sorted()
    }
}

/// What a row says, in the order the list shows the kinds: hidden files
/// first, then what can't be put back alone, what works, what rests, and
/// the boxes that never ended (Chris, 22 Dec 2026).
enum BoxRowKind: Int, Equatable, Sendable, CaseIterable {
    case hidden
    case lostDisk
    case unsure
    case working
    case starting
    case resting
    /// Its host is up, nothing runs in it.
    case idle
    case unfinished
    /// A start that never finished.
    case stuck
    /// The box ended, its VM did not.
    case vmOnly
    case recovering
    case leftovers

    /// The person's to settle.
    var needsYou: Bool {
        switch self {
        case .hidden, .lostDisk, .unsure, .idle, .unfinished, .stuck, .vmOnly: true
        case .working, .starting, .resting, .recovering, .leftovers: false
        }
    }

    /// Something is broken, not only unfinished.
    var isBroken: Bool { self == .hidden || self == .lostDisk || self == .unsure }

    /// An agent is in it.
    var isLive: Bool { self == .working || self == .resting }
}

/// The boxes and the hidden folders in, the list's rows out. Pure.
enum BoxRows {
    static func rows(_ boxes: [BoxListing], stranded: [StrandedBoxMount], now: Date) -> [BoxRow] {
        var rows: [(row: BoxRow, kind: BoxRowKind, at: Date)] = []
        var testBoxes: [BoxListing] = []
        var testMounts: [StrandedBoxMount] = []
        for mount in stranded {
            if BoxOwnTestFolder(mount.folder) != nil {
                testMounts.append(mount)
            } else {
                rows.append((.hidden(mount), .hidden, .distantPast))
            }
        }
        for box in boxes where stranded.contains(where: { $0.folder == box.project }) == false {
            if isLeftover(box, now: now) {
                testBoxes.append(box)
            } else {
                rows.append((.box(box), kind(box, now: now), box.lastActive))
            }
        }
        var sorted = rows.sorted {
            if $0.kind != $1.kind { return $0.kind.rawValue < $1.kind.rawValue }
            return $0.at == $1.at ? $0.row.id < $1.row.id : $0.at > $1.at
        }.map(\.row)
        if testBoxes.isEmpty == false || testMounts.isEmpty == false {
            sorted.append(.leftovers(boxes: testBoxes, mounts: testMounts))
        }
        return sorted
    }

    /// A box in a folder rv's own tests named that nothing holds any more.
    /// One whose host is up is a test still running.
    static func isLeftover(_ box: BoxListing, now: Date) -> Bool {
        guard BoxOwnTestFolder(box.project) != nil else { return false }
        switch BoxListRender.kind(box, now: now) {
        case .unfinished, .stuck, .blocked, .vmOnly: return true
        case .working, .idle, .starting, .recovering: return false
        }
    }

    static func kind(_ row: BoxRow, now: Date) -> BoxRowKind {
        switch row {
        case .hidden: .hidden
        case .leftovers: .leftovers
        case .box(let box): kind(box, now: now)
        }
    }

    static func kind(_ box: BoxListing, now: Date) -> BoxRowKind {
        switch BoxListRender.kind(box, now: now) {
        case .working: BoxListRender.isResting(box, now: now) ? .resting : .working
        case .idle: .idle
        case .unfinished: .unfinished
        case .starting: .starting
        case .stuck: .stuck
        case .recovering: .recovering
        case .blocked: box.block == .lostDisk ? .lostDisk : .unsure
        case .vmOnly: .vmOnly
        }
    }

    // MARK: Words

    /// The agent named in it, while it works or from its last seat list.
    static func agent(_ box: BoxListing) -> String? {
        (box.running.first?.agent ?? box.agents.first?.agent).map(DisplayedText.field)
    }

    /// `today`, `yesterday`, `on Saturday`, `on Dec 2`.
    static func day(_ date: Date, now: Date, timeZone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        switch days {
        case ...0: return "today"
        case 1: return "yesterday"
        case 2..<7: return "on " + self.date(date, format: "EEEE", timeZone: timeZone)
        default: return "on " + self.date(date, format: "MMM d", timeZone: timeZone)
        }
    }

    static func date(_ date: Date, format: String, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    /// The row's words after the folder and the agent.
    static func say(_ row: BoxRow, now: Date, timeZone: TimeZone) -> String {
        guard case .box(let box) = row else {
            if case .hidden = row { return "your files are hidden behind a dead box" }
            return "from rv's own tests, nothing of yours"
        }
        let day = day(box.lastActive, now: now, timeZone: timeZone)
        switch kind(box, now: now) {
        case .working: return box.running.first.map(step) ?? "working"
        case .resting: return "resting"
        case .starting: return "starting"
        case .idle: return "left open \(day), work waiting"
        case .unfinished: return "didn't end \(day), work waiting"
        case .stuck: return "got stuck starting \(day)"
        case .vmOnly: return "ended, but its VM is still on"
        case .recovering: return "being put back now"
        case .lostDisk: return "lost its disk in a restart"
        case .unsure, .hidden, .leftovers: return "rv can't tell which copy is yours"
        }
    }

    /// `↗ localhost:4173`: where a live box serves on this Mac, on its own
    /// dim line under the box (Chris, 23 Dec 2026: here and on the box's end
    /// line, never over the agent); nil when it serves nothing.
    static func serving(_ ports: [Int]) -> String? {
        guard ports.isEmpty == false else { return nil }
        return "↗ " + ports.map { "localhost:\($0)" }.joined(separator: ", ")
    }

    /// The last thing an agent did, or that it works.
    static func step(_ other: BoxEndRender.Other) -> String {
        if let step = other.step, step.isEmpty == false { return DisplayedText.field(step) }
        return "working"
    }

    static func leftoverName(_ count: Int) -> String { count == 1 ? "1 leftover" : "\(count) leftovers" }

    /// What `rv box close` does to it: `lands its work`.
    static func closing(_ kind: BoxRowKind) -> String {
        switch kind {
        case .hidden: "puts your files back"
        case .lostDisk: "frees the folder"
        case .leftovers: "clears them"
        case .vmOnly: "turns its VM off"
        case .stuck: "stops it"
        case .working, .resting, .starting, .idle, .unfinished, .recovering, .unsure: "lands its work"
        }
    }

    /// `2 working · 1 resting · 1 needs you · 3.1 GB`.
    static func summary(_ rows: [BoxRow], now: Date, memory: Bool, separator: String = " · ") -> String {
        let kinds = rows.map { kind($0, now: now) }
        let working = kinds.filter { $0 == .working }.count
        let resting = kinds.filter { $0 == .resting }.count
        let starting = kinds.filter { $0 == .starting }.count
        let needs = kinds.filter(\.needsYou).count
        var parts: [String] = []
        if working > 0 { parts.append("\(working) working") }
        if starting > 0 { parts.append("\(starting) starting") }
        if resting > 0 { parts.append("\(resting) resting") }
        if parts.isEmpty { parts.append("nothing running") }
        if needs > 0 { parts.append(needs == 1 ? "1 needs you" : "\(needs) need you") }
        let held = rows.reduce(0) { total, row in
            switch row {
            case .box(let box): total + (box.memoryInUseMiB ?? 0)
            case .leftovers(let boxes, _): total + boxes.reduce(0) { $0 + ($1.memoryInUseMiB ?? 0) }
            case .hidden: total
            }
        }
        if memory, held > 0 { parts.append(BoxEndRender.memory(held)) }
        return parts.joined(separator: separator)
    }
}
