import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVSecrets

extension BoxAgentFrontDoor {
    /// What the start screen says of the project's own keys: how many rv
    /// gives the box (``BoxProjectKeys``) and the services it goes without.
    /// `held`: the logins the profile stages. A key in one of the project's
    /// files is the box copy's to hand over (`BoxKeyCount`).
    static func projectKeys(
        agent: BoxAgentLogin, project: String, held: [String], home: HomeDirectory
    ) -> (ready: Int, missing: [String]) {
        guard case .success(let configuration) = SecretsRun.configuration(SecretsEnvironment.live(home: home)) else { return (0, []) }
        return projectKeys(
            agent: agent, project: URL(fileURLWithPath: project, isDirectory: true), held: held,
            home: URL(fileURLWithPath: home.rawValue, isDirectory: true), configuration: configuration)
    }

    static func projectKeys(
        agent: BoxAgentLogin, project: URL, held: [String], home: URL, configuration: SecretsConfiguration
    ) -> (ready: Int, missing: [String]) {
        let inFiles = Set(ProjectEnvFiles.keys(in: project).map(\.name))
        let choice = BoxProjectKeys.choose(
            project: project, home: home, configuration: configuration, agent: agent, taken: inFiles.union(held))
        var missing: [String] = []
        for name in choice.missing where inFiles.contains(name) == false {
            let title = KeyBook.service(named: name).title
            if missing.contains(title) == false { missing.append(title) }
        }
        return (choice.names.count, missing)
    }
}
