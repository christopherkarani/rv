import Foundation
import RVDomain
import RVIsolation
import RVSecrets
import RVTheme

/// `rv keys` inside a project: the keys its `.env.schema` lists, test and
/// live under one name, who used each, and the one that is missing with who
/// asked for it (approved page, 21 Dec 2026).
/// The keys it doesn't list follow, so none seem gone.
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
        /// `KeyService.id`, on a row that opens; empty on a live line.
        var id = ""
    }

    struct Screen: Equatable, Sendable {
        var project: String
        var ready: Int
        var total: Int
        var rows: [Row]
        /// What to type for the first missing key.
        var next: (command: String, about: String)?
        /// The logins this project doesn't list.
        var others: [KeysBoard.Service] = []

        static func == (lhs: Screen, rhs: Screen) -> Bool {
            lhs.project == rhs.project && lhs.ready == rhs.ready && lhs.total == rhs.total && lhs.rows == rhs.rows && lhs.others == rhs.others
                && lhs.next?.command == rhs.next?.command && lhs.next?.about == rhs.next?.about
        }
    }

    static func screen(
        _ project: ProjectKeys, secrets: [SecretDefinition], report: KeysGlance.Report, use: KeyUse,
        noted: KeyProjects.Project?, inFiles: Set<String> = [], facts: KeyFacts = KeyFacts(), now: Date, calendar: Calendar = .current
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
                    rows.append(Row(mark: .resting, title: title, name: name, kind: "", who: "only in .env, open to read", id: service.id))
                    loose = true
                    continue
                }
                if key.isOptional {
                    rows.append(Row(mark: .resting, title: title, name: name, kind: "", who: "optional", id: service.id))
                    continue
                }
                let ask = noted?.asks.last { $0.name == key.name }
                missing.append(Row(
                    mark: .missing, title: title, name: name, kind: "", who: "missing",
                    asked: ask.map { asked($0, now: now, calendar: calendar) }, id: service.id))
                if next == nil { next = add(service) }
                continue
            }
            let mine = use[key.name]
            let trouble = report.keys.first { $0.name == key.name }.flatMap {
                KeysBoard.need($0, service: service, note: "", use: mine)
            }
            let health = KeyHealth.of(secrets.filter { $0.name == key.name }, use: use, facts: facts)
            let who = health.when(now: now, calendar: calendar)
            let paired = kept.contains(live)
            rows.append(Row(
                mark: trouble != nil ? .broken : health.tried ? .ready : .resting, title: title, name: name, kind: paired ? "test" : "",
                who: trouble?.why ?? who, id: service.id))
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
        let listed = Set(project.keys.map { KeyBook.service(named: $0.name).id })
        let rest = KeysBoard.board(
            secrets.filter { listed.contains(KeyBook.service(named: $0.name).id) == false }, report: report, use: use, facts: facts, now: now,
            calendar: calendar)
        let others = rest.services + rest.needs.map { .init(id: $0.id, title: $0.title, note: $0.note, when: $0.why, tried: false) }
        return Screen(
            project: summary.name, ready: summary.ready, total: summary.total, rows: rows + missing, next: next, others: others)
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

    static func header(_ screen: Screen, ink: Ink, width: Int) -> String {
        let trouble = screen.rows.contains { $0.mark == .missing || $0.mark == .broken }
        return ink.header(
            "\(CommandVocabulary.Command.keys.rawValue) · \(screen.project)", state: trouble ? .watching : .on,
            right: screen.total == 0 ? "no keys listed" : "\(screen.ready) of \(screen.total) ready", width: width)
    }

    /// The list under the header: this project's keys, then the others.
    static func rows(_ screen: Screen, ink: Ink, width: Int) -> [KeysBoard.Line] {
        var lines: [KeysBoard.Line] = []
        let title = max(13, (screen.rows.map(\.title.count).max() ?? 0) + 2)
        let name = max(21, (screen.rows.map(\.name.count).max() ?? 0) + 1)
        for row in screen.rows {
            let who = switch row.mark {
            case .missing, .broken: ink.warn(row.who)
            case .ready, .resting: ink.detail(row.who)
            }
            let body = MCPGlance.pad(row.title, title) + MCPGlance.pad(ink.detail(row.name), name)
                + MCPGlance.pad(row.kind, 8) + who
            let text = switch row.mark {
            case .ready: "  \(ink.good(KeysBoard.dot)) \(body)"
            case .resting: "  \(ink.detail("○")) \(body)"
            case .missing, .broken: ink.bar(.warn, "\(ink.warn(KeysBoard.triangle)) \(body)")
            }
            lines.append(.init(text: text, service: row.id.isEmpty ? nil : row.id))
            if let asked = row.asked {
                for line in Ink.wrapped(asked, width: width - 4, maxLines: 2) {
                    lines.append(.init(text: ink.bar(.warn, "  " + ink.detail(line))))
                }
            }
        }
        if screen.rows.isEmpty == false { lines.append(.init(text: "")) }
        if screen.others.isEmpty == false {
            lines.append(.init(text: "  " + ink.detail("Your other keys")))
            for service in screen.others {
                lines.append(.init(text: KeysBoard.row(service, title: title, note: name + 8, ink: ink), service: service.id))
            }
            lines.append(.init(text: ""))
        }
        return lines
    }

    static func lines(_ screen: Screen, ink: Ink, width: Int = 80) -> [String] {
        var lines = [header(screen, ink: ink, width: width), ""] + rows(screen, ink: ink, width: width).map(\.text)
        if let next = screen.next {
            lines.append(
                "  " + (next.about.isEmpty ? "\(ink.hintMark) \(ink.command(next.command))" : MCPGlance.hint(next.command, next.about, ink)))
        } else {
            lines.append("  " + MCPGlance.hint("rv run npm run dev", "your app gets these keys", ink))
        }
        return lines
    }
}
