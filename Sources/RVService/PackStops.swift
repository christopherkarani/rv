import Foundation
import RVDomain
import RVPacks

/// What a pack really stops on the host, from its rules' own examples:
/// `rv packs` and `rv protect <tool>` never list a check that only logs.
///
/// Left out: medium and low rules (`Severity.blocksByDefault`), the rules
/// the host's stop list cuts (`LeanStops`), those that run once a copy is
/// kept, and placeholders no command reaches. `PackToolListTests` runs what
/// is left through the host's ruling, so a list that drifts from the rules
/// fails there.
public enum PackStops {
    public struct Stop: Equatable, Sendable {
        /// The rule's id (`core.git:reset-hard`).
        public var id: RuleID
        /// The rule's example, as rvd is asked about it.
        public var command: String
        public var rule: DestructiveRule
        public var guidance: RuleGuidance

        /// The example as a person would read it: test examples end in a
        /// made-up name (`docker volume prune my-app`).
        public var shown: String { PackStops.shown(command) }
    }

    /// Stops in `document`, critical first, then high, in the pack's order;
    /// raw `curl` calls after the tool's own commands.
    public static func of(_ document: PackDocument) -> [Stop] {
        let guidance = Dictionary(
            document.guidance.map { ($0.ruleID.pattern, $0) }, uniquingKeysWith: { first, _ in first })
        let stops = document.destructive.compactMap { rule -> Stop? in
            guard rule.pattern != "(?!)", rule.severity.blocksByDefault,
                  runs(RuleID(pack: document.id, pattern: rule.name)) == false,
                  let guidance = guidance[rule.name], let command = guidance.examples.stop.first
            else { return nil }
            return Stop(id: RuleID(pack: document.id, pattern: rule.name), command: command, rule: rule, guidance: guidance)
        }
        return sorted(stops)
    }

    /// Worst first across several packs (a tool's), each command once.
    public static func of(_ documents: [PackDocument]) -> [Stop] {
        var seen: Set<String> = []
        return sorted(documents.flatMap { of($0) }).filter { seen.insert($0.shown).inserted }
    }

    /// `command` without the made-up name test examples end in.
    public static func shown(_ command: String) -> String {
        command.hasSuffix(" my-app") ? String(command.dropLast(" my-app".count)) : command
    }

    private static func sorted(_ stops: [Stop]) -> [Stop] {
        func rank(_ stop: Stop) -> (Int, Int, Int) {
            let raw = stop.command.hasPrefix("curl ") || stop.command.hasPrefix("http ")
            let contrived = stop.command.contains("$(") || stop.command.contains("&&")
            return (contrived ? 1 : 0, raw ? 1 : 0, stop.rule.severity == .critical ? 0 : 1)
        }
        return stops.enumerated()
            .sorted { lhs, rhs in
                let left = rank(lhs.element), right = rank(rhs.element)
                return left == right ? lhs.offset < rhs.offset : left < right
            }
            .map(\.element)
    }

    /// Whether the host lets `rule`'s command run even with the pack on.
    private static func runs(_ rule: RuleID) -> Bool {
        LeanStops.inRepoCleanupRules.contains(rule) || LeanStops.copyFirstRules.contains(rule)
            || LeanStops.movesWithinHomeRules.contains(rule) || LeanStops.benignDiskRules.contains(rule)
            || copiedFirst.contains(rule)
    }

    /// What runs once rv has kept a copy (`LeanStops.copyFirstRules`,
    /// `AskTier.ask`), as a person says it: `rv protect <tool>` lists these
    /// apart from the stops, and `rv undo` brings them back. Only commands
    /// a test shows the host's ruling runs with a copy
    /// (`PackToolListTests`).
    public static let undoable: [PackID: [String]] = [
        .coreGit: ["git branch -D", "git restore FILE", "git checkout -- FILE"],
    ]

    /// Rules whose example deletes one file or a branch rv can keep: the
    /// host runs it once a copy is kept (`AskTier.ask`) and stops it when
    /// none can be, so it isn't promised as a stop.
    static let copiedFirst: Set<RuleID> = [
        RuleID(pack: .coreGit, pattern: "branch-force-delete"),
        RuleID(pack: PackID(rawValue: "loadbalancer.haproxy"), pattern: "haproxy-config-delete"),
        RuleID(pack: PackID(rawValue: "loadbalancer.nginx"), pattern: "nginx-config-delete"),
        RuleID(pack: PackID(rawValue: "loadbalancer.traefik"), pattern: "traefik-config-delete"),
        RuleID(pack: PackID(rawValue: "monitoring.prometheus"), pattern: "prometheus-rules-file-delete"),
        RuleID(pack: PackID(rawValue: "remote.ssh"), pattern: "ssh-remote-sudo-rm"),
    ]
}
