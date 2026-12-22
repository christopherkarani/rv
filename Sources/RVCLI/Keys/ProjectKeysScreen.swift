import Foundation
import RVDomain
import RVIsolation
import RVTheme

/// `rv keys` inside a project: the keys its `.env.schema` lists, test and
/// live under one name, who used each, and the one that is missing with who
/// asked for it (approved page, 21 Dec 2026).
enum ProjectKeysScreen {
    enum Mark: Equatable, Sendable { case ready, resting, missing, broken }

    /// The keys a project's own files still hold.
    static func inFiles(_ project: ProjectKeys) -> Set<String> { Set(ProjectEnvFiles.keys(in: project.root).map(\.name)) }

    struct Row: Equatable, Sendable {
        var mark: Mark
        /// `Stripe`; empty on the live line under a test one.
        var title: String
        var name: String
        /// `test`, `live`, or empty.
        var kind: String
        /// `claude · 2m ago`, `only you`, `missing`.
        var who: String
        /// Under a missing row: `claude asked 4m ago, to send the receipt email`.
        var asked: String?
    }

    struct Screen: Equatable, Sendable {
        var project: String
        var ready: Int
        var total: Int
        var rows: [Row]
        /// What to type for the first missing key.
        var next: (command: String, about: String)?

        static func == (lhs: Screen, rhs: Screen) -> Bool {
            lhs.project == rhs.project && lhs.ready == rhs.ready && lhs.total == rhs.total && lhs.rows == rhs.rows
                && lhs.next?.command == rhs.next?.command && lhs.next?.about == rhs.next?.about
        }
    }

    static func screen(
        _ project: ProjectKeys, secrets: [SecretDefinition], report: KeysGlance.Report, use: KeyUse,
        noted: KeyProjects.Project?, inFiles: Set<String> = [], now: Date, calendar: Calendar = .current
    ) -> Screen {
        let kept = Set(secrets.map(\.name))
        var rows: [Row] = [], missing: [Row] = []
        var next: (String, String)?
        var loose = false
        for key in project.keys {
            let service = KeyBook.service(named: key.name)
            let title = KeysBoard.field(service.title), name = KeysBoard.field(key.name)
            let live = KeyPair.live(key.name)
            guard kept.contains(key.name) else {
                // It works, from a file any agent here can open.
                if inFiles.contains(key.name) {
                    rows.append(Row(mark: .resting, title: title, name: name, kind: "", who: "only in .env, open to read"))
                    loose = true
                    continue
                }
                if key.isOptional {
                    rows.append(Row(mark: .resting, title: title, name: name, kind: "", who: "optional"))
                    continue
                }
                let ask = noted?.asks.last { $0.name == key.name }
                missing.append(Row(
                    mark: .missing, title: title, name: name, kind: "", who: "missing",
                    asked: ask.map { asked($0, now: now, calendar: calendar) }))
                if next == nil { next = add(service) }
                continue
            }
            let mine = use[key.name]
            let trouble = report.keys.first { $0.name == key.name }.flatMap {
                KeysBoard.need($0, service: service, note: "", use: mine)
            }
            var who = mine.last.map { KeysGlance.day($0, now: now, calendar: calendar) } ?? "not used yet"
            if mine.last != nil, let by = mine.lastBy { who = "\(KeysBoard.field(by)) · \(who)" }
            let paired = kept.contains(live)
            rows.append(Row(
                mark: trouble == nil ? .ready : .broken, title: title, name: name, kind: paired ? "test" : "",
                who: trouble?.why ?? who))
            if let trouble, next == nil { next = (trouble.next, "") }
            if paired {
                let allowed = noted?.live.contains(key.name) == true
                rows.append(Row(
                    mark: allowed ? .ready : .resting, title: "", name: "", kind: "live",
                    who: allowed ? "agents here use it, you said so" : "only you"))
            }
        }
        if next == nil, loose { next = ("rv keys find", "keep the ones in .env") }
        let summary = project.summary(kept.union(inFiles))
        return Screen(
            project: summary.name, ready: summary.ready, total: summary.total, rows: rows + missing, next: next)
    }

    /// `rv keys add resend`, and what it does.
    static func add(_ service: KeyService) -> (String, String) {
        ("rv keys add \(KeysBoard.typed(service))", service.pageHost.map { "opens \($0), then copy" } ?? "copy it first")
    }

    /// `claude asked 4m ago, to send the receipt email`.
    static func asked(_ ask: KeyProjects.Ask, now: Date, calendar: Calendar) -> String {
        let who = ask.agent.map(DisplayedText.field) ?? "an agent"
        let when = KeysGlance.day(ask.time, now: now, calendar: calendar)
        return "\(who) asked \(when)" + (ask.why.map { ", " + DisplayedText.field($0) } ?? "")
    }

    static func lines(_ screen: Screen, ink: Ink, width: Int = 80) -> [String] {
        let trouble = screen.rows.contains { $0.mark == .missing || $0.mark == .broken }
        var lines = [
            ink.header(
                "\(CommandVocabulary.Command.keys.rawValue) · \(screen.project)", state: trouble ? .watching : .on,
                right: screen.total == 0 ? "no keys listed" : "\(screen.ready) of \(screen.total) ready", width: width),
            "",
        ]
        let title = max(13, (screen.rows.map(\.title.count).max() ?? 0) + 2)
        let name = max(21, (screen.rows.map(\.name.count).max() ?? 0) + 1)
        for row in screen.rows {
            let who = switch row.mark {
            case .missing, .broken: ink.warn(row.who)
            case .ready, .resting: ink.detail(row.who)
            }
            let body = MCPGlance.pad(row.title, title) + MCPGlance.pad(ink.detail(row.name), name)
                + MCPGlance.pad(row.kind, 8) + who
            switch row.mark {
            case .ready: lines.append("  \(ink.good(KeysBoard.dot)) \(body)")
            case .resting: lines.append("  \(ink.detail("○")) \(body)")
            case .missing, .broken: lines.append(ink.bar(.warn, "\(ink.warn(KeysBoard.triangle)) \(body)"))
            }
            if let asked = row.asked {
                for line in Ink.wrapped(asked, width: width - 4, maxLines: 2) { lines.append(ink.bar(.warn, "  " + ink.detail(line))) }
            }
        }
        if screen.rows.isEmpty == false { lines.append("") }
        if let next = screen.next {
            lines.append(
                "  " + (next.about.isEmpty ? "\(ink.hintMark) \(ink.command(next.command))" : MCPGlance.hint(next.command, next.about, ink)))
        } else {
            lines.append("  " + MCPGlance.hint("rv run npm run dev", "your app gets these keys", ink))
        }
        return lines
    }
}
