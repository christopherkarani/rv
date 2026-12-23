import Foundation
import RVDomain
import RVTheme

/// What rv asks before it closes a box and says once it did: the same
/// words in `rv box close` and in the open `rv box list`. Pure.
enum BoxCloseWords {
    static func place(_ row: BoxRow, home: String?) -> String {
        guard let folder = row.folder else { return BoxRows.leftoverName(row.leftoverFolders.count) }
        return DisplayedText.field(BoxPlan.displayPath(folder, home: home))
    }

    /// `End claude in ~/shop, and bring the work home?`; nil when no agent
    /// is in any of them.
    static func endQuestion(_ rows: [BoxRow], home: String?, now: Date) -> String? {
        let live = rows.filter { BoxRows.kind($0, now: now).isLive }
        guard live.isEmpty == false else { return nil }
        let who = live.map { row in "\(agents(row)) in \(place(row, home: home))" }
        return "End \(who.joined(separator: ", ")), and bring the work home?"
    }

    /// `claude`, `claude and codex`, `the agent`.
    static func agents(_ row: BoxRow) -> String {
        guard case .box(let box) = row else { return "the agent" }
        let names = box.running.map { DisplayedText.field($0.agent) }
        switch names.count {
        case 0: return BoxRows.agent(box) ?? "the agent"
        case 1: return names[0]
        default: return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
    }

    /// `Free ~/api? Its last changes stay in a disk image.`; nil when none
    /// of them lost its disk.
    static func freeQuestion(_ rows: [BoxRow], home: String?, now: Date) -> String? {
        let lost = rows.filter { BoxRows.kind($0, now: now) == .lostDisk }.map { place($0, home: home) }
        guard let last = lost.last else { return nil }
        return lost.count == 1
            ? "Free \(last)? Its last changes stay in a disk image."
            : "Free \(lost.dropLast().joined(separator: ", ")) and \(last)? Their last changes stay in disk images."
    }

    /// What the owner check names.
    static func freeSummary(_ rows: [BoxRow], home: String?, now: Date) -> String {
        let lost = rows.filter { BoxRows.kind($0, now: now) == .lostDisk }.map { place($0, home: home) }
        return "put \(lost.joined(separator: ", ")) back as it was and keep the old box's changes in a disk image"
    }

    /// The spinner's words.
    static func doing(_ row: BoxRow, home: String?, now: Date) -> String {
        switch BoxRows.kind(row, now: now) {
        case .hidden: "Taking the dead box's disk away"
        case .lostDisk: "Freeing \(place(row, home: home))"
        case .leftovers: "Clearing leftovers"
        default: "Closing \(place(row, home: home))"
        }
    }

    static let unsure = "rv won't guess which copy is yours"

    /// The line under the open list once one closed.
    static func note(_ row: BoxRow, _ outcome: BoxCloseRender.Outcome, home: String?) -> BoxBoard.Note {
        let place = place(row, home: home)
        switch outcome {
        case .landed(let files, _, let memory):
            let landed = files == 0 ? "nothing changed" : "\(BoxDoneRender.count(files, "file")) landed"
            return .done("\(place) closed", landed + (memory.map { " · \(BoxEndRender.memory($0)) back" } ?? ""))
        case .cleared: return .done("\(place) closed", "nothing was in it")
        case .putBack: return .done("Your files are back in \(place)", "nothing lost")
        case .uncovered: return .done("Took the dead box's disk off \(place)", "nothing deleted")
        case .freed: return .done("\(place) is yours again", "old changes kept in a disk image")
        case .tidied(let count): return .done("\(BoxRows.leftoverName(count)) cleared", "in the trash for 7 days")
        case .failed(let why): return .failed(place, why)
        }
    }

    /// `rv box close <folder>`'s answer, step by step.
    static func result(_ row: BoxRow, _ outcome: BoxCloseRender.Outcome, home: String?, ink: Ink) -> String {
        let place = place(row, home: home)
        func done(_ text: String, _ after: String = "") -> String {
            "  \(ink.done) " + text + (after.isEmpty ? "" : "  " + ink.detail(after))
        }
        func next(_ command: String, _ words: String) -> [String] {
            ["", "  \(ink.hintMark) " + ink.command(command) + "   " + ink.detail(words)]
        }
        var lines: [String]
        switch outcome {
        case .landed(let files, let stopped, let memory):
            lines = stopped.map { done("\(DisplayedText.field($0)) stopped") }
            lines.append(files == 0 ? done("Nothing had changed") : done("\(BoxDoneRender.count(files, "file")) landed in \(place)"))
            lines.append(done(ink.name("Box closed"), memory.map { BoxEndRender.memory($0) + " back" } ?? ""))
            if files > 0 {
                lines += next("rv undo", "in \(place), takes \(files == 1 ? "that file" : "those \(files) files") back")
            }
        case .cleared: lines = [done(ink.name("Box closed"), "nothing was in it")]
        case .putBack:
            lines = [done("Took the dead box's disk away"), done(ink.name("Your files are back in \(place)"), "nothing lost")]
                + next("rv claude", "in \(place), starts a new box")
        case .uncovered: lines = [done(ink.name("Took the dead box's disk off \(place)"), "nothing deleted")]
        case .freed(let image):
            lines = [done(ink.name("\(place) is yours again"))]
            if let image {
                lines.append("    " + ink.detail("changes: " + DisplayedText.field(BoxPlan.displayPath(image, home: home))))
            }
        case .tidied(let count):
            lines = [done(ink.name("\(BoxRows.leftoverName(count)) cleared"), "in the trash for 7 days")]
        case .failed(let why): lines = ["  \(ink.stopped) \(place)  " + ink.detail(why)]
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// A folder rv leaves alone, and where to look.
    static func leftAlone(_ place: String, ink: Ink) -> String {
        "  \(ink.stopped) \(place)  " + ink.detail(unsure + ". Both are as they were") + "\n"
            + "  \(ink.hintMark) " + ink.command("rv doctor") + "   " + ink.detail("says what it found") + "\n"
    }
}
