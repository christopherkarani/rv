import Foundation
import RVIsolation
import RVSecrets
import RVTheme

/// What `rv keys add` says once the key is kept: what agents can do with
/// it, who was waiting for it, and the way to let them do more.
extension KeyAddRun {
    /// Every name that reads the same stored value starts from the new one.
    static func swapped(_ name: String, kept: [SecretDefinition], configDirectory: URL) {
        guard let source = kept.first(where: { $0.name == name })?.source else { return }
        for secret in kept where secret.source == source { KeySwaps.note(secret.name, configDirectory: configDirectory) }
        // A project on the live key is served it under the plain name.
        if KeyPair.isLive(name) { KeySwaps.note(KeyPair.base(name), configDirectory: configDirectory) }
    }

    static func after(
        _ target: Target, secrets: SecretsEnvironment, directory: URL, home: URL, boxes: [String], ink: Ink
    ) -> [String] {
        let base = KeyPair.base(target.name)
        let title = KeysBoard.field(target.service.title)
        let typed = KeysBoard.typed(target.service)
        if target.replaces {
            return [
                "", "  \(ink.good(KeysBoard.dot)) Running agents use it from their next call",
                "  " + ink.detail("Remember to delete the old key at \(title)."),
            ]
        }
        if target.isLive {
            return [
                "", "  Only you use a live key. For agents, inside the one project that needs it:",
                "  " + MCPGlance.hint("rv keys \(typed) live", "asks for Touch ID", ink),
            ]
        }
        let kept: [SecretDefinition]
        switch SecretsRun.configuration(secrets) {
        case .success(let loaded): kept = loaded.secrets
        case .failure: kept = []
        }
        var lines = [""]
        if target.agents == [ownerOnly] {
            lines.append("  Only you use it. Agents never get it.")
        } else if let delivery = kept.first(where: { $0.name == target.name })?.delivery {
            let words = KeyReach.words(target.service, delivery)
            lines.append("  Agents can \(words.can).")
            if let cannot = words.cannot { lines.append("  They can't \(cannot).") }
        }
        var now = waiting(base, target.service, secrets: secrets, boxes: boxes, ink: ink)
        if case .found(let project) = ProjectKeys.find(from: directory, home: home), project.keys.contains(where: { $0.name == base }) {
            let missing = project.missing(Set(kept.map(\.name)))
            now.append("  " + (missing.isEmpty
                ? "\(ink.good(KeysBoard.dot)) \(KeysBoard.field(project.name)) has every key it lists"
                : ink.detail("\(KeysBoard.field(project.name)) still needs \(MCPAdoptText.spelledList(missing.map { KeysBoard.field(KeyBook.service(named: $0.name).title) }))")))
        }
        if now.isEmpty == false { lines += [""] + now }
        lines.append("")
        let more = target.agents == [ownerOnly] ? nil : KeyReach.actions[target.service.id]?.first { action in
            kept.first { $0.name == target.name }.flatMap { KeyReach.rules($0.delivery) }?.contains { $0 == GatewayAllowance(action.rule) } == false
        }
        lines.append("  " + (more.map { MCPGlance.hint("rv keys \(typed) allow \($0.word)", "let them do more", ink) }
            ?? MCPGlance.hint("rv keys \(typed)", "open it", ink)))
        return lines
    }

    /// `● claude in shop has it now  it asked 4m ago`, for every agent that
    /// asked; what they asked for is then answered.
    private static func waiting(
        _ base: String, _ service: KeyService, secrets: SecretsEnvironment, boxes: [String], ink: Ink
    ) -> [String] {
        var lines: [String] = []
        let now = secrets.now()
        KeyProjects.update(secrets.configDirectory) { projects in
            for path in projects.projects.keys.sorted() {
                let asks = (projects.projects[path]?.asks ?? []).filter { $0.name == base || KeyBook.service(named: $0.name).id == service.id }
                guard let latest = asks.map(\.time).max() else { continue }
                let who = MCPFixText.unique(asks.compactMap(\.agent).map(KeysBoard.field))
                let name = who.isEmpty ? "The agent" : MCPAdoptText.spelledList(who)
                let has = who.count > 1 ? "have" : "has"
                let when = boxes.contains(path) ? "\(has) it now" : "\(has) it from the next run"
                lines.append(
                    "  \(ink.good(KeysBoard.dot)) \(name) in \(KeysBoard.field(URL(fileURLWithPath: path).lastPathComponent)) \(when)  "
                        + ink.detail("it asked \(KeysGlance.ago(latest, now: now))"))
                projects.projects[path]?.asks.removeAll { asks.contains($0) }
            }
        }
        return lines
    }
}
