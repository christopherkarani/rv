import Foundation
import RVDomain
import RVIsolation
import RVTheme

/// `rv keys` as the approved page draws it
/// (https://claude.ai/artifact/UeGJDUCmqLLnzjQyDwHkMu, 21 Dec 2026).
/// Anywhere: the logins this Mac keeps, one row a service. Inside a project
/// with an `.env.schema`: the keys that project lists, by name, and the one
/// that is missing. Pure: no value is read, shown or needed.
enum KeysBoard {
    /// Something for the person to do, on a bar.
    struct Need: Equatable, Sendable {
        var title: String
        var note: String
        var why: String
        var next: String
    }

    struct Service: Equatable, Sendable {
        var title: String
        /// `git, gh and the API`.
        var note: String
        /// `yesterday`, `not used yet`.
        var when: String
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
        _ secrets: [SecretDefinition], report: KeysGlance.Report, use: KeyUse, projects: [Project] = [], now: Date,
        calendar: Calendar = .current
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
            let last = names.compactMap { use[$0].last }.max()
            board.services.append(Service(
                title: field(service.title), note: note,
                when: last.map { KeysGlance.day($0, now: now, calendar: calendar) } ?? "not used yet"))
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
            return Need(title: field(service.title), note: note, why: "\(count) refused today", next: "rv keys \(word)")
        }
        return Need(title: field(service.title), note: note, why: field(why), next: "rv keys rotate \(word)")
    }

    /// The word a person types for a service: `stripe`, or the name itself.
    static func typed(_ service: KeyService) -> String {
        KeyBook.find(service.id) == nil ? field(service.usualName) : service.id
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
        let short = board.projects.contains { $0.ready < $0.total }
        var right = board.logins == 1 ? "1 login" : "\(board.logins) logins"
        if let place = board.place { right += " · \(place)" }
        var lines = [
            ink.header(word, state: board.needs.isEmpty && short == false ? .on : .watching, right: right, width: width), "",
        ]
        let titles = board.services.map(\.title) + board.needs.map(\.title) + board.projects.map(\.name)
        let notes = board.services.map(\.note) + board.needs.map(\.note)
        let title = min(28, max(14, (titles.map(\.count).max() ?? 0) + 2))
        let note = min(26, max(20, (notes.map(\.count).max() ?? 0) + 1))
        for service in board.services {
            lines.append(
                "  \(ink.good(dot)) " + MCPGlance.pad(service.title, title) + MCPGlance.pad(ink.detail(service.note), note)
                    + ink.detail(service.when))
        }
        for need in board.needs {
            lines.append(ink.bar(
                .warn,
                "\(ink.warn(triangle)) " + MCPGlance.pad(need.title, title) + MCPGlance.pad(ink.detail(need.note), note)
                    + ink.warn(need.why)))
            lines.append(ink.bar(.warn, "  \(ink.hintMark) \(ink.command(need.next))"))
        }
        if board.services.isEmpty == false || board.needs.isEmpty == false { lines.append("") }
        if board.projects.isEmpty == false {
            lines.append("  " + ink.detail("Projects"))
            for project in board.projects {
                let ready = project.ready == project.total
                let count = "\(project.ready) of \(project.total) ready"
                lines.append(
                    "  \(ready ? ink.good(dot) : ink.warn(triangle)) " + MCPGlance.pad(project.name, title)
                        + (ready ? ink.detail(count) : count + ink.detail(" · \(MCPGlance.some(project.missing, 2)) missing")))
            }
            lines.append("")
        }
        lines.append("  " + MCPGlance.hint("rv keys find", "look for keys lying around this Mac", ink))
        return lines
    }

    static let triangle = MCPFixText.triangle
    static let dot = "●"

    static func field(_ text: String) -> String { DisplayedText.field(text) }
}

/// Where kept keys live, by the name this system gives it.
enum SecretsPlace {
    #if canImport(Darwin)
    static let store = "Keychain"
    #else
    static let store = "your keyring"
    #endif
}
