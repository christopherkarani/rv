import Foundation
import RVDomain
import RVIsolation
import RVSecrets
import RVTheme

/// `rv keys` as the approved page draws it
/// (https://claude.ai/artifact/8BPVYxVbq3LwJcGBQSe4oE, 22 Dec 2026).
/// Anywhere: the logins this Mac keeps, one row a service, with a green dot
/// only once a key worked. Inside a project with an `.env.schema`: the keys
/// that project lists, by name, the one that is missing, then the others.
/// Pure: no value is read, shown or needed.
enum KeysBoard {
    /// Something for the person to do, on a bar.
    struct Need: Equatable, Sendable {
        /// `KeyService.id`.
        var id = ""
        var title: String
        var note: String
        var why: String
        var next: String
    }

    struct Service: Equatable, Sendable {
        /// `KeyService.id`.
        var id = ""
        var title: String
        /// `git, gh and the API`.
        var note: String
        /// `codex · yesterday`, `checked 2m ago`, `not tried yet`.
        var when: String
        /// It was used, or its provider said it works.
        var tried = true
    }

    /// A project rv has seen: `shop  4 of 5 ready · Resend missing`.
    struct Project: Equatable, Sendable {
        var name: String
        var ready: Int
        var total: Int
        /// Titles of what is missing.
        var missing: [String] = []
    }

    struct Board: Equatable, Sendable {
        var logins = 0
        /// `in Keychain`, when every one is.
        var place: String?
        var services: [Service] = []
        var needs: [Need] = []
        var projects: [Project] = []
    }

    // MARK: Fold

    static func board(
        _ secrets: [SecretDefinition], report: KeysGlance.Report, use: KeyUse, facts: KeyFacts = KeyFacts(), projects: [Project] = [],
        now: Date, calendar: Calendar = .current
    ) -> Board {
        var order: [String] = []
        var kept: [String: [SecretDefinition]] = [:]
        for secret in secrets {
            let id = KeyBook.service(named: secret.name).id
            if kept[id] == nil { order.append(id) }
            kept[id, default: []].append(secret)
        }
        var board = Board(logins: order.count, projects: projects)
        let inKeychain = secrets.allSatisfy { if case .keychain = $0.source { true } else { false } }
        if secrets.isEmpty == false, inKeychain { board.place = "in \(SecretsPlace.store)" }
        for id in order {
            let mine = kept[id] ?? []
            let service = KeyBook.service(named: mine[0].name)
            let names = mine.map(\.name)
            let note = KeyBook.note(service, kept: names) ?? pairNote(names)
            let rows = report.keys.filter { names.contains($0.name) }
            if let need = rows.lazy.compactMap({ need($0, service: service, note: note, use: use[$0.name]) }).first {
                board.needs.append(need)
                continue
            }
            let health = KeyHealth.of(mine, use: use, facts: facts)
            if health.turnedDown {
                board.needs.append(Need(
                    id: id, title: field(service.title), note: note, why: "\(field(service.answersAs)) turned it down",
                    next: "rv keys rotate \(typed(service))"))
                continue
            }
            board.services.append(Service(
                id: id, title: field(service.title), note: note, when: health.when(now: now, calendar: calendar), tried: health.tried))
        }
        return board
    }

    private static func pairNote(_ names: [String]) -> String {
        names.contains(where: KeyPair.isLive) ? (names.allSatisfy(KeyPair.isLive) ? "live, only you" : "test and live") : ""
    }

    /// What stops a key from working, and the one command for it.
    static func need(_ row: KeysGlance.Row, service: KeyService, note: String, use: KeyUse.Key) -> Need? {
        let word = typed(service)
        let why: String
        switch row.state {
        case .working, .unused: return nil
        case .rejected: why = "\(service.title) turned it down"
        case .expired: why = "ran out \(row.expires ?? "")"
        case .expiresSoon: why = "runs out \(row.expires ?? "")"
        case .needsRule:
            let count = max(1, use.refusedToday)
            return Need(id: service.id, title: field(service.title), note: note, why: "\(count) refused today", next: "rv keys \(word)")
        }
        return Need(id: service.id, title: field(service.title), note: note, why: field(why), next: "rv keys rotate \(word)")
    }

    /// The word a person types for a service: `stripe`, or the name itself.
    static func typed(_ service: KeyService) -> String {
        field(service.typed)
    }

    // MARK: Render

    static func lines(_ board: Board, ink: Ink, width: Int = 80) -> [String] {
        let word = CommandVocabulary.Command.keys.rawValue
        guard board.logins > 0 || board.projects.isEmpty == false else {
            return [
                ink.header(word, right: "none yet", width: width), "",
                "  " + MCPGlance.hint("rv keys add", "copy a key first, or say whose: rv keys add stripe", ink),
                "  " + MCPGlance.hint("rv keys find", "look for keys lying around this Mac", ink),
            ]
        }
        return [header(board, ink: ink, width: width), ""] + rows(board, ink: ink).map(\.text)
            + ["  " + MCPGlance.hint("rv keys find", "look for keys lying around this Mac", ink)]
    }

    /// One line of a list, and the service it opens when it is a row.
    struct Line: Equatable, Sendable {
        var text: String
        var service: String?
    }

    static func header(_ board: Board, ink: Ink, width: Int) -> String {
        let short = board.projects.contains { $0.ready < $0.total }
        var right = board.logins == 1 ? "1 login" : "\(board.logins) logins"
        if let place = board.place { right += " · \(place)" }
        return ink.header(
            CommandVocabulary.Command.keys.rawValue, state: board.needs.isEmpty && short == false ? .on : .watching, right: right, width: width)
    }

    static func rows(_ board: Board, ink: Ink) -> [Line] {
        var lines: [Line] = []
        let (title, note) = columns(board)
        for service in board.services { lines.append(Line(text: row(service, title: title, note: note, ink: ink), service: service.id)) }
        for need in board.needs {
            lines.append(Line(text: ink.bar(
                .warn,
                "\(ink.warn(triangle)) " + MCPGlance.pad(need.title, title) + MCPGlance.pad(ink.detail(need.note), note)
                    + ink.warn(need.why)), service: need.id))
            lines.append(Line(text: ink.bar(.warn, "  \(ink.hintMark) \(ink.command(need.next))")))
        }
        if board.services.isEmpty == false || board.needs.isEmpty == false { lines.append(Line(text: "")) }
        if board.projects.isEmpty == false {
            lines.append(Line(text: "  " + ink.detail("Projects")))
            for project in board.projects {
                let ready = project.ready == project.total
                let count = "\(project.ready) of \(project.total) ready"
                lines.append(Line(
                    text: "  \(ready ? ink.good(dot) : ink.warn(triangle)) " + MCPGlance.pad(project.name, title)
                        + (ready ? ink.detail(count) : count + ink.detail(" · \(MCPGlance.some(project.missing, 2)) missing"))))
            }
            lines.append(Line(text: ""))
        }
        return lines
    }

    static func columns(_ board: Board) -> (title: Int, note: Int) {
        let titles = board.services.map(\.title) + board.needs.map(\.title) + board.projects.map(\.name)
        let notes = board.services.map(\.note) + board.needs.map(\.note)
        return (min(28, max(14, (titles.map(\.count).max() ?? 0) + 2)), min(26, max(22, (notes.map(\.count).max() ?? 0) + 1)))
    }

    /// `● GitHub        git, gh and the API   codex · yesterday`.
    static func row(_ service: Service, title: Int, note: Int, ink: Ink) -> String {
        "  \(service.tried ? ink.good(dot) : ink.detail("○")) " + MCPGlance.pad(service.title, title)
            + MCPGlance.pad(ink.detail(service.note), note) + ink.detail(service.when)
    }

    static let triangle = MCPFixText.triangle
    static let dot = "●"

    static func field(_ text: String) -> String { DisplayedText.field(text) }
}

/// Whether a set of keys is known to work, and since when: from the calls
/// that went through, else from the provider's answer when it was added.
struct KeyHealth: Equatable, Sendable {
    var last: Date?
    var lastBy: String?
    var checked: Date?
    /// Its provider said no when it was added, and nothing has worked since.
    var turnedDown = false

    var tried: Bool { last != nil || checked != nil }

    static func of(_ secrets: [SecretDefinition], use: KeyUse, facts: KeyFacts) -> KeyHealth {
        var health = KeyHealth()
        if let latest = secrets.map({ use[$0.name] }).filter({ $0.last != nil }).max(by: { ($0.last ?? .distantPast) < ($1.last ?? .distantPast) }) {
            (health.last, health.lastBy) = (latest.last, latest.lastBy)
        }
        let known = secrets.compactMap { facts[$0] }
        health.checked = known.filter(\.works).compactMap(\.asked).max()
        health.turnedDown = health.tried == false && known.contains { $0.answer == .rejected }
        return health
    }

    /// `codex · yesterday`, `checked 2m ago`, `not tried yet`.
    func when(now: Date, calendar: Calendar) -> String {
        if let last { return (lastBy.map { KeysBoard.field($0) + " · " } ?? "") + KeysGlance.day(last, now: now, calendar: calendar) }
        return checked.map { "checked " + KeysGlance.day($0, now: now, calendar: calendar) } ?? "not tried yet"
    }

    /// The same for a page's corner, where the agents have a line of their
    /// own: `worked 2m ago`.
    func corner(now: Date, calendar: Calendar) -> String {
        last.map { "worked " + KeysGlance.day($0, now: now, calendar: calendar) } ?? when(now: now, calendar: calendar)
    }
}

/// Where kept keys live, by the name this system gives it.
enum SecretsPlace {
    #if canImport(Darwin)
    static let store = "Keychain"
    static let yours = "your Keychain"
    #else
    static let store = "your keyring"
    static let yours = "your keyring"
    #endif
}
