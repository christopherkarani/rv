import Foundation
import Testing
import RVDomain
import RVEngine
import RVPacks
import RVPolicy
@testable import RVService
import Synchronization

/// The service's cache of recent calls' derivations: kept per (command, cwd,
/// enabled packs) for the packs it came from, bounded and short-lived, and
/// never a verdict: what a call reads from disk is read again on a hit.
@Suite("Evaluation memo cache", .serialized)
struct EvaluationMemoCacheTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func key(_ command: String) -> EvaluationMemoCache.Key {
        EvaluationMemoCache.Key(command: command, cwd: "/tmp/repo", enabledPacks: dayOnePackIDs)
    }

    private static func version(_ packs: [PackSnapshot]) -> EvaluationMemoCache.PacksVersion {
        EvaluationMemoCache.PacksVersion(snapshots: packs, compiled: packs.map(\.id))
    }

    @Test func aKeptMemoIsFoundForTheSameKeyAndPacks() throws {
        let packs = try PackRegistry.loadDayOne()
        var cache = EvaluationMemoCache()
        cache.keep(EvaluationMemo(), for: Self.key("git status"), packs: Self.version(packs), at: Self.now)
        #expect(cache.memo(for: Self.key("git status"), packs: Self.version(packs), at: Self.now) != nil)
        #expect(cache.memo(for: Self.key("git status "), packs: Self.version(packs), at: Self.now) == nil)
        let otherCwd = EvaluationMemoCache.Key(command: "git status", cwd: "/tmp/other", enabledPacks: dayOnePackIDs)
        #expect(cache.memo(for: otherCwd, packs: Self.version(packs), at: Self.now) == nil)
    }

    @Test func aPackChangeDropsTheEntry() throws {
        let packs = try PackRegistry.loadDayOne()
        var cache = EvaluationMemoCache()
        cache.keep(EvaluationMemo(), for: Self.key("rm -rf build"), packs: Self.version(packs), at: Self.now)
        var changed = packs
        changed[0].keywords.append("zzz-new-keyword")
        #expect(cache.memo(for: Self.key("rm -rf build"), packs: Self.version(changed), at: Self.now) == nil)
        #expect(cache.count == 0)
        // Same snapshots, a different compiled set: also a different version.
        cache.keep(EvaluationMemo(), for: Self.key("rm -rf build"), packs: Self.version(packs), at: Self.now)
        let fewer = EvaluationMemoCache.PacksVersion(snapshots: packs, compiled: packs.dropFirst().map(\.id))
        #expect(cache.memo(for: Self.key("rm -rf build"), packs: fewer, at: Self.now) == nil)
    }

    @Test func anEntryExpires() throws {
        let packs = Self.version(try PackRegistry.loadDayOne())
        var cache = EvaluationMemoCache()
        cache.keep(EvaluationMemo(), for: Self.key("ls"), packs: packs, at: Self.now)
        let later = Self.now.addingTimeInterval(EvaluationMemoCache.lifetime)
        #expect(cache.memo(for: Self.key("ls"), packs: packs, at: later) == nil)
        cache.keep(EvaluationMemo(), for: Self.key("ls"), packs: packs, at: Self.now)
        // A clock that went backwards is no proof of freshness.
        #expect(cache.memo(for: Self.key("ls"), packs: packs, at: Self.now.addingTimeInterval(-1)) == nil)
    }

    @Test func theCacheIsBoundedLeastRecentlyUsedFirst() throws {
        let packs = Self.version(try PackRegistry.loadDayOne())
        var cache = EvaluationMemoCache()
        for index in 0..<EvaluationMemoCache.capacity {
            cache.keep(EvaluationMemo(), for: Self.key("echo \(index)"), packs: packs, at: Self.now)
        }
        _ = cache.memo(for: Self.key("echo 0"), packs: packs, at: Self.now)
        cache.keep(EvaluationMemo(), for: Self.key("echo new"), packs: packs, at: Self.now)
        #expect(cache.count == EvaluationMemoCache.capacity)
        #expect(cache.memo(for: Self.key("echo 0"), packs: packs, at: Self.now) != nil)
        #expect(cache.memo(for: Self.key("echo 1"), packs: packs, at: Self.now) == nil)
    }

    @Test func outsideTheKeyIsNeverKept() throws {
        let packs = Self.version(try PackRegistry.loadDayOne())
        var cache = EvaluationMemoCache()
        for command in ["cat ~root/.ssh/id_rsa", "ls ~+/x", "cat ~\"root\"/.ssh/id_rsa", "cat ~'root'/x",
                        String(repeating: "a", count: 20_000)] {
            cache.keep(EvaluationMemo(), for: Self.key(command), packs: packs, at: Self.now)
        }
        cache.keep(EvaluationMemo(enabled: false), for: Self.key("ls"), packs: packs, at: Self.now)
        #expect(cache.count == 0)
        #expect(EvaluationMemoCache.admits("cd ~/x && ls ~ && echo ~"))
        // A quote after a tilde may unquote to `~user`: not kept (stricter, never wrong).
        #expect(EvaluationMemoCache.admits("echo '~'") == false)
    }

    // MARK: - Through the shell door

    @Test func aWarmCallReadsTheSymlinkAgain() throws {
        let home = try isolatedHomeDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let ssh = home.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        try "host *".write(to: ssh.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        let repo = home.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "notes".write(to: repo.appendingPathComponent("plain.txt"), atomically: true, encoding: .utf8)
        let link = repo.appendingPathComponent("notes").path
        let cwd = try #require(WorkingDirectory(validating: repo.path))
        let homeDirectory = try #require(HomeDirectory(validating: home.path))
        let command = "cat notes"
        func decide() -> EvaluationResult {
            GatedEvaluate().evaluateAgent(
                EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
                cwd: cwd, home: homeDirectory, now: Self.now
            )
        }
        let key = EvaluationMemoCache.Key(command: command, cwd: cwd.rawValue, enabledPacks: dayOnePackIDs)

        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: repo.appendingPathComponent("plain.txt").path)
        #expect(decide().decision == .allow)
        #expect(EvaluationMemoCache.shared.withLock { $0.holds(key) })

        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: ssh.appendingPathComponent("config").path)
        guard case .deny(let deny) = decide().decision else {
            Issue.record("a read through a link into ~/.ssh must deny on a warm call")
            return
        }
        #expect(deny.ruleID.pack == .coreSecrets)

        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: repo.appendingPathComponent("plain.txt").path)
        #expect(decide().decision == .allow)
    }

    @Test func aWarmCallWritesTheSameEffects() throws {
        let home = try guardHome(mode: "enforce")
        defer { remove(home) }
        let repo = try effectRepo(in: home, named: "repo", dropping: ["dropped.env"])
        let cwd = try #require(WorkingDirectory(validating: repo.path))
        let inputs = EvaluationInputs.gather(home: home, cwd: cwd, environment: [:])
        let request = EvaluationRequest(command: ShellCommand(rawValue: "rm -rf ~/Documents"), enabledPacks: dayOnePackIDs)
        let cold = GatedEvaluate().decideAgent(request, cwd: cwd, home: home, now: Self.now, inputs: inputs)
        let warm = GatedEvaluate().decideAgent(request, cwd: cwd, home: home, now: Self.now, inputs: inputs)
        #expect(cold.effects.isEmpty == false)
        #expect(warm.effects == cold.effects)
        #expect(warm.result == cold.result)
    }

    @Test func aPolicyChangeIsReadOnTheNextCall() throws {
        let home = try guardHome(mode: "enforce")
        defer { remove(home) }
        let repo = URL(fileURLWithPath: home.rawValue).appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".rv"), withIntermediateDirectories: true)
        let cwd = try #require(WorkingDirectory(validating: repo.path))
        let request = EvaluationRequest(command: ShellCommand(rawValue: "git status"), enabledPacks: dayOnePackIDs)
        func decide() -> EvaluationResult {
            GatedEvaluate().evaluateAgent(request, cwd: cwd, home: home, now: Self.now)
        }
        let before = decide()
        // A typed-rules file rv cannot read fails closed on the very next call.
        try "schema_version = [".write(
            to: repo.appendingPathComponent(".rv/policy.toml"), atomically: true, encoding: .utf8)
        let after = decide()
        #expect(before.decision == .allow, "\(before.decision)")
        guard case .deny(let deny) = after.decision else {
            Issue.record("an unreadable repo policy must deny on a warm call, got \(after.decision)")
            return
        }
        #expect(deny.ruleID == BuiltinRule.typedRulesInvalid.ruleID)
    }
}
