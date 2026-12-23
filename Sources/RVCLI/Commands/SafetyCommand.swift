import ArgumentParser
import Foundation
import RVDomain
import RVPolicy
import RVService

struct Safety: GateCommand {
    static let configuration = CommandConfiguration(
        commandName: "safety",
        abstract: "Show or set normal or strict."
    )

    @Argument(help: "normal or strict.")
    var level: String?

    @Flag(name: .customLong("propose"), help: "Send normal to the owner as a proposal; change nothing now.")
    var propose = false

    func step(in world: World) throws(Stop) -> GateStep {
        let home = try world.requireHome()
        guard let level else {
            let workspace = URL(fileURLWithPath: world.workspace, isDirectory: true)
            return .say(Reply(ManagedGate.effectiveSafety(home: home, workspace: workspace).rawValue + "\n"))
        }
        guard let level = SafetyLevel(rawValue: level) else { throw .usage("expected normal or strict", exit: 1) }
        return .make(GateChange(
            summary: "set safety to \(level.rawValue)",
            // Normal is looser than strict: from an agent, a proposal.
            asks: level == .normal ? .ownerOrProposal(.safetyNormal, proposeOnly: propose) : .owner,
            write: { authority in
                try SafetyStore(configDirectory: RVPolicyPaths.configDirectory(home: home))
                    .saveMachine(level, by: authority)
                return Reply(level.rawValue + "\n")
            }))
    }
}
