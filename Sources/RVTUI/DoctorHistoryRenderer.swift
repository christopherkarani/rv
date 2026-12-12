import RVDomain
import RVPresentation
import RVTheme

/// `rv doctor history` and bare `rv`'s `Since you last looked:` lines, in
/// rv ink: the day blue-white, each break red with its grey why and cost,
/// then who fixed it in green, or amber while it waits on the person.
public struct DoctorHistoryRenderer: Sendable {
    /// A local day (`Fri 11 Dec`) and time (`20:12`) for epoch seconds.
    public var day: @Sendable (Int64) -> String
    public var time: @Sendable (Int64) -> String

    public init(day: @escaping @Sendable (Int64) -> String, time: @escaping @Sendable (Int64) -> String) {
        self.day = day
        self.time = time
    }

    /// A why longer than this goes on its own grey line.
    static let inlineWidth = 60

    /// The whole page, newest day first, each day's stories in time order.
    public func render(_ stories: [DoctorHistoryStory], palette: Palette) -> [String] {
        let ink = Ink(palette)
        let summary = DoctorHistoryStories.week(stories)
        var lines = [ink.detail("Last 7 days · " + (summary?.header ?? "nothing broke"))]
        var days: [(String, [DoctorHistoryStory])] = []
        for story in stories.sorted(by: { $0.at < $1.at }) {
            let name = day(story.at)
            if let index = days.firstIndex(where: { $0.0 == name }) {
                days[index].1.append(story)
            } else {
                days.append((name, [story]))
            }
        }
        for (name, group) in days.reversed() {
            lines.append("")
            lines.append(ink.name(name))
            for (index, story) in group.enumerated() {
                if index > 0 { lines.append("") }
                lines += storyLines(story, ink: ink)
            }
        }
        return lines
    }

    func storyLines(_ story: DoctorHistoryStory, ink: Ink) -> [String] {
        let pad = String(repeating: " ", count: 9)
        var lines: [String] = []
        if let opened = story.opened {
            let head = "  \(time(opened.at))  \(ink.stopped) \(opened.head)"
            if let why = opened.why {
                if opened.head.count + why.count > Self.inlineWidth {
                    lines.append(head)
                    lines.append(pad + ink.detail(why))
                } else {
                    lines.append(head + " " + ink.detail("· " + why))
                }
            } else {
                lines.append(head)
            }
            if let cost = story.cost { lines.append(pad + ink.detail("cost: " + cost)) }
        }
        if let closed = story.closed {
            let who = closed.kind == .healed ? "Healed by rv" : "Fixed by you"
            lines.append("  \(time(closed.at))  \(ink.done) \(who) " + ink.detail("· " + Self.lowerFirst(closed.words)))
            if story.opened == nil, let cost = story.cost { lines.append(pad + ink.detail("cost: " + cost)) }
        } else if story.waits {
            lines.append(pad + "\(ink.watched) Waits on you " + ink.detail("· ")
                + ink.command("\(CommandVocabulary.program) doctor"))
        }
        return lines
    }

    /// `Put Claude Code's hook back` → `put Claude Code's hook back`; a
    /// word that starts with two capitals (`RVApprovals`) or `rv` stays.
    public static func lowerFirst(_ text: String) -> String {
        let characters = Array(text)
        guard characters.count > 1, characters[0].isUppercase, characters[1].isUppercase == false else { return text }
        return characters[0].lowercased() + String(characters.dropFirst())
    }

    /// `Since you last looked:` and up to three lines, then the hint; none
    /// when there is nothing new.
    public func since(_ lines: [DoctorSinceLine], palette: Palette) -> [String] {
        guard lines.isEmpty == false else { return [] }
        let ink = Ink(palette)
        var out = [ink.detail("Since you last looked:")]
        for line in lines {
            let glyph = line.healed ? ink.done : ink.watched
            out.append("  \(glyph) \(line.head) at \(time(line.at))" + (line.detail.map { " " + ink.detail("· " + $0) } ?? ""))
        }
        out.append("")
        out.append(ink.hint("What happened:", command: "\(CommandVocabulary.program) doctor history"))
        return out
    }
}
