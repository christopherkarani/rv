import Foundation
import RVDomain
import RVHistory
import RVPacks
import RVPolicy

/// What rv stopped on this Mac in the last seven days, by the pack and rule
/// that did it, from rvd's decision log: the counts `rv protect` leads with
/// (Chris, 22 Dec 2026, choice 1).
///
/// While rv only watches, the counts are the would-stops (and any real
/// stops); otherwise only real stops. Commands the host's stop list lets
/// run (`DecisionWouldBe.isLeanCut`), rv's own proof calls and commands rv
/// could not check are never counted.
public struct PackWeek: Equatable, Sendable {
    public static let window: TimeInterval = 7 * 24 * 60 * 60

    /// One stop.
    public struct Hit: Equatable, Sendable {
        /// The rule logged, as the pack's own rule where a built-in one
        /// stands for it (`PackWeek.packRule`).
        public var rule: RuleID
        public var command: String?
        public var host: LedgerHost
        public var time: Date

        public init(rule: RuleID, command: String?, host: LedgerHost, time: Date) {
            self.rule = rule
            self.command = command
            self.host = host
            self.time = time
        }
    }

    /// Newest first.
    public var hits: [Hit]

    public init(hits: [Hit] = []) {
        self.hits = hits.sorted { $0.time > $1.time }
    }

    /// The last week in `home`'s decision log; empty when it is off.
    public static func load(home: HomeDirectory, now: Date = Date(), watching: Bool) -> PackWeek {
        let directory = RVPolicyPaths.configDirectory(home: home)
        guard DecisionLog.isEnabled(inConfigDirectory: directory) else { return PackWeek() }
        return PackWeek(
            records: DecisionLog(configDirectory: directory).stops(since: now.addingTimeInterval(-window), now: now).records,
            watching: watching)
    }

    init(records: [DecisionRecord], watching: Bool) {
        self.init(hits: records.compactMap { record in
            guard record.tag == nil else { return nil }
            let logged: String?
            if let wouldBe = record.wouldBe {
                guard watching, wouldBe.verdict == .denied, wouldBe.isLeanCut == false else { return nil }
                logged = wouldBe.rule
            } else {
                logged = record.verdict == .denied ? record.rule : nil
            }
            guard let logged, let rule = RuleID(rawValue: logged) else { return nil }
            return Hit(rule: Self.packRule(rule, command: record.command), command: record.command, host: record.host, time: record.time)
        })
    }

    public func count(in packs: [PackID]) -> Int {
        let packs = Set(packs)
        return hits.count { packs.contains($0.rule.pack) }
    }

    public func count(of rule: RuleID) -> Int { hits.count { $0.rule == rule } }

    /// The built-in rules that read a git or file command stand for the
    /// pack rule a person knows it by: `git reset --hard` is Git's stop
    /// whichever layer read it first.
    public static func packRule(_ rule: RuleID, command: String?) -> RuleID {
        let text = command ?? ""
        func git(_ pattern: String) -> RuleID { RuleID(pack: .coreGit, pattern: pattern) }
        switch BuiltinRule(rule) {
        case .workingTreeDiscard?:
            if text.contains("reset") { return git("reset-hard") }
            if text.contains("clean") { return git("clean-force") }
            return git(text.contains("restore") ? "restore-worktree" : "checkout-discard")
        case .remoteBranchMutation?, .remoteSharedBranchMutation?:
            return git("push-force-long")
        case .outOfRepoWrite?, .unresolvedPath?, .protectedPathMutation?:
            return RuleID(pack: .coreFilesystem, pattern: "rm-rf-root-home")
        default:
            return rule
        }
    }
}
