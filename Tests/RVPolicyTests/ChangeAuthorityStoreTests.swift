import Foundation
import RVDomain
import RVHistory
import Testing
@testable import RVPolicy

/// Each store asks for the owner's word where the write happens, so a
/// command or a daemon route that forgot to ask cannot loosen the gate.
@Suite("Change authority: stores")
struct ChangeAuthorityStoreTests {
    private let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)

    private struct Place {
        let home: HomeDirectory
        let workspace: URL
        var config: URL { RVPolicyPaths.configDirectory(home: home) }
        var session: PolicyWorkspace { PolicyWorkspace(home: home, workspace: workspace) }
        var words: [String] {
            AuditLedger(configDirectory: config).events(AuditFilter(kinds: ["config", "policy"]))
                .map { $0.detail["authorized_by"] ?? "" }
        }

        /// The files under the config directory and the workspace, by
        /// content, leaving out locks.
        func contents() throws -> [String: Data] {
            var found: [String: Data] = [:]
            for root in [URL(fileURLWithPath: home.rawValue), workspace] {
                let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
                while let file = files?.nextObject() as? URL {
                    guard file.lastPathComponent.hasSuffix("lock") == false,
                        try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
                    else { continue }
                    found[file.path] = try Data(contentsOf: file)
                }
            }
            return found
        }
    }

    private func withPlace(_ body: (Place) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-change-authority-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        try body(Place(home: try #require(HomeDirectory(validating: root.path)), workspace: workspace))
    }

    private func rule(_ pattern: String, _ verdict: TypedRuleVerdict) -> PolicyDocumentRule {
        PolicyDocumentRule(
            id: RuleID(pack: .typedGit, pattern: pattern), verdict: verdict,
            predicate: .gitPush(force: .exactly(.force), branch: "main"))
    }

    /// `change` is refused for want of the owner, and leaves every file,
    /// the audit log included, as it was.
    private func expectRefused(
        _ place: Place, _ what: Comment, sourceLocation: SourceLocation = #_sourceLocation, _ change: () throws -> Void
    ) throws {
        let before = try place.contents()
        do {
            try change()
            Issue.record("made without the owner: \(what)", sourceLocation: sourceLocation)
        } catch let refused as ConfigChangeUnrecorded {
            #expect(refused.reason == .ownerNotAsked, what, sourceLocation: sourceLocation)
        } catch ObserveConfigWriteError.unrecorded(let refused) {
            #expect(refused.reason == .ownerNotAsked, what, sourceLocation: sourceLocation)
        }
        #expect(try place.contents() == before, what, sourceLocation: sourceLocation)
    }

    @Test func aSettingNobodyApprovedIsNotLoosened() throws {
        try withPlace { place in
            let safety = SafetyStore(configDirectory: place.config)
            try safety.saveMachine(.strict, by: .testOwner)
            try expectRefused(place, "safety") { try safety.saveMachine(.normal, by: .notAsked) }

            let hosts = HostModeStore(configDirectory: place.config)
            let now = Date(timeIntervalSince1970: 1_764_252_720)
            try expectRefused(place, "host off") { try hosts.save(.off, for: .claude, by: .notAsked) }
            try expectRefused(place, "pause") {
                try hosts.savePause(GuardWindow(startingAt: now, lasting: 600), by: .notAsked)
            }
            try expectRefused(place, "observe") { try hosts.setObserveAll(since: now, by: .notAsked) }
            try hosts.setAuto(since: now, by: .notAsked)
            try expectRefused(place, "auto off") { try hosts.setAuto(since: nil, by: .notAsked) }

            try expectRefused(place, "pack off") {
                try PacksConfigStore.save(PacksConfig(disabled: ["core.git"]), home: place.home, by: .notAsked)
            }

            let allowlist = AllowlistStore(baseDirectory: place.config)
            let resetHard = AllowlistEntry(
                selector: .rule(try #require(RuleID(rawValue: "core.git:reset-hard"))), reason: "ok", addedAt: now)
            try expectRefused(place, "allowlist") { try allowlist.add(resetHard, tty: tty, by: .notAsked) }
            // What says it tightens is held to it.
            try expectRefused(place, "allowlist, called a tightening") {
                try allowlist.pin(resetHard, by: .tightening("allowlist exception removed"))
            }
        }
    }

    @Test func aRuleNobodyApprovedDoesNotLoosen() throws {
        try withPlace { place in
            let store = TypedRuleStore(baseDirectory: place.config)
            let deny = PolicyDocument(rules: [rule("force-push-main", .deny)])
            try expectRefused(place, "machine allow") {
                try store.saveMachine(PolicyDocument(rules: [rule("push", .allow)]), by: .notAsked)
            }
            try expectRefused(place, "repo allow") {
                try store.saveRepo(
                    PolicyDocument(rules: [rule("push", .allow)]), workspace: place.workspace, by: .notAsked)
            }
            // Adding a deny tightens; dropping it does not.
            try store.saveMachine(deny, by: .notAsked)
            try expectRefused(place, "deny dropped") { try store.saveMachine(PolicyDocument(), by: .notAsked) }

            let now = Date()
            let ceiling = try PolicyCeilingTOML.parse("""
                schema_version = 1

                [[rule]]
                id = "typed.git:no-force-push"
                verdict = "deny"
                predicate = "gitPush"
                force = "force"
                """)
            try place.session.replaceCeiling(ceiling, now: now, by: .notAsked)
            try expectRefused(place, "ceiling dropped") {
                try place.session.replaceCeiling(PolicyCeiling(), now: now, by: .notAsked)
            }
            #expect(place.words.allSatisfy { $0 == "none" })
        }
    }

    /// The one loosening an agent may make on its own: its rule relaxes a
    /// pack's stop to a question, ends on its own, and says so in the log.
    @Test func anAgentsRuleSavesUnderItsOwnWord() throws {
        try withPlace { place in
            let now = Date()
            let ask = rule("force-push-main", .ask)
            try expectRefused(place, "ask, nobody asked") {
                _ = try place.session.saveRule(ask, layer: .machine, now: now, by: .notAsked)
            }
            guard case .saved(let saved) = try place.session.saveRule(
                ask, layer: .machine, now: now, by: .unasked(.agentRule))
            else {
                Issue.record("expected the agent's rule to save")
                return
            }
            #expect(saved.rule.expiresAt != nil)
            #expect(place.words == [ChangeAuthority.Unasked.agentRule.rawValue])

            // The owner's word keeps it for good.
            guard case .saved(let kept) = try place.session.saveRule(ask, layer: .machine, now: now, by: .testOwner)
            else {
                Issue.record("expected the owner's rule to save")
                return
            }
            #expect(kept.rule.expiresAt == nil)
            #expect(place.words.last == "owner (test)")
        }
    }
}
