import Foundation
import Testing
import RVDomain
import RVPacks
import RVPolicy
@testable import RVService
import RVIPC

/// G5: the owner's packs in `~/.config/rv/packs`, loaded beside the
/// bundled catalog. They only add stops; a bad one is refused alone.
@Suite struct CustomPacksTests {
    static let acme = PackID(unchecked: "custom.acme")

    static func acmeJSON(pattern: String = #"\bacme\s+rollback\s+--env\s+prod\b"#) -> String {
        """
        {
          "schema_version": 1,
          "id": "custom.acme",
          "name": "Acme",
          "description": "Acme deploy tool.",
          "keywords": ["acme"],
          "destructive_patterns": [
            {
              "name": "prod-rollback",
              "pattern": \(jsonString(pattern)),
              "severity": "critical",
              "description": "Rolls production back.",
              "safer_command": "acme status --env prod",
              "examples": {
                "stop": ["acme rollback --env prod"],
                "allow": ["acme rollback --env staging"]
              }
            }
          ]
        }
        """
    }

    static func jsonString(_ text: String) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: [text]), as: UTF8.self)
            .dropFirst().dropLast().description
    }

    static func home() throws -> HomeDirectory {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-g5-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return try #require(HomeDirectory(validating: url.path))
    }

    static func write(_ text: String, _ name: String, home: HomeDirectory, mode: Int = 0o600) throws {
        let folder = CustomPackDirectory.url(home: home)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
    }

    static func world(_ set: LiveCompileSet, wanted: [PackID]) throws -> LiveEvaluateWorld {
        set.readyWorld(
            wanted: WalkedPackIDs(ids: wanted),
            store: AllowOnceStore(baseDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("rv-g5-ao-\(UUID().uuidString)")),
            grants: EphemeralAllowOnceTable(),
            clock: { Date(timeIntervalSince1970: 1_700_000_000) })
    }

    static func decide(_ command: String, _ set: LiveCompileSet, home: HomeDirectory) async throws -> Decision {
        let wanted = EvaluationWorld.walkedPackIDs(home: home).ids
        let door = try Self.world(set, wanted: wanted)
        let result = await door.apply(
            EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: wanted), cwd: nil)
        return result.decision
    }

    // MARK: - Parity: no custom pack, nothing changes

    @Test func noPacksFolder_libraryAndSelectionAreTheBundledOnes() throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let library = try PackLibraries.current(home: home)
        #expect(library.index == (try PackRegistry.loadIndex()))
        #expect(library.custom == .empty)
        #expect(EvaluationWorld.resolveSnapshots(nil, home: home) == EvaluationWorld.resolveSnapshots(nil))
        let list = try PacksFacade.list(home: home)
        #expect(list.totalCount == 89)
        #expect(list.refusedCustomPacks.isEmpty)
        #expect(list.packs.contains(where: \.isCustom) == false)
        #expect(try PacksFacade.effectiveIDs(home: home) == dayOnePackIDs)
    }

    @Test func emptyPacksFolder_isTheBundledOnes() throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try FileManager.default.createDirectory(
            at: CustomPackDirectory.url(home: home), withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        #expect(try PackLibraries.current(home: home).index == (try PackRegistry.loadIndex()))
    }

    // MARK: - Loader

    @Test func validPack_listsAsYoursAndOff_thenProtectTurnsItOn() throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try Self.write(Self.acmeJSON(), "acme.json", home: home)

        let list = try PacksFacade.list(home: home)
        let row = try #require(list.packs.first { $0.id == Self.acme })
        #expect(row.isCustom && row.enabled == false && row.category == "custom")
        #expect(list.totalCount == 90)
        #expect(try PacksFacade.effectiveIDs(home: home).contains(Self.acme) == false)

        try PacksFacade.preflight(home: home, ids: [Self.acme.rawValue])
        let result = try PacksFacade.enableTightening(home: home, ids: [Self.acme.rawValue])
        #expect(result.changed == [Self.acme])
        #expect(try PacksFacade.effectiveIDs(home: home).contains(Self.acme))
    }

    @Test func protectTools_customAnswersToItsFileName_neverTakesABundledName() throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try Self.write(Self.acmeJSON(), "acme.json", home: home)
        // A custom pack named like a bundled tool.
        try Self.write(
            Self.acmeJSON().replacingOccurrences(of: "custom.acme", with: "custom.redis")
                .replacingOccurrences(of: "\"Acme\"", with: "\"Redis\""),
            "redis.json", home: home)
        let tools = try ProtectTools.current(home: home)
        guard case .found(let acme) = tools.resolve("acme") else {
            Issue.record("acme must name the custom pack")
            return
        }
        #expect(acme.packID == Self.acme)
        guard case .found(let redis) = tools.resolve("redis") else {
            Issue.record("redis must still name the bundled pack")
            return
        }
        #expect(redis.packID.rawValue == "database.redis")
        guard case .found(let byID) = tools.resolve("custom.redis") else {
            Issue.record("the id still names the custom pack")
            return
        }
        #expect(byID.packID.rawValue == "custom.redis")
    }

    @Test func badPack_failsClosedAlone_withOneLineWhy() throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try Self.write(Self.acmeJSON(), "acme.json", home: home)
        try Self.write(Self.acmeJSON(pattern: "(unclosed").replacingOccurrences(of: "custom.acme", with: "custom.broken"),
                       "broken.json", home: home)
        try Self.write("{ nope", "garbled.json", home: home)

        let library = try PackLibraries.current(home: home)
        #expect(library.customDocuments.map(\.id) == [Self.acme])
        let broken = try #require(library.custom.problem(for: PackID(unchecked: "custom.broken")))
        #expect(broken.why.hasPrefix("rule prod-rollback: pattern does not compile"))
        #expect(library.custom.problem(for: PackID(unchecked: "custom.garbled"))?.why == "not valid JSON (a pack is one JSON object)")
        #expect(CustomPacksFacade.refusal(for: "custom.broken", home: home) == broken)
        #expect(CustomPacksFacade.refusal(for: "broken", home: home) == broken)

        #expect(throws: PacksCommandError.customPackRefused(broken)) {
            try PacksFacade.preflight(home: home, ids: ["custom.broken"])
        }
        let list = try PacksFacade.list(home: home)
        #expect(list.refusedCustomPacks.map(\.label) == ["custom.broken", "custom.garbled"])
    }

    @Test func linksAndFilesOthersCanWriteAreRefused() throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try Self.write(Self.acmeJSON(), "shared.json", home: home, mode: 0o666)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("rv-g5-\(UUID().uuidString).json")
        try Data(Self.acmeJSON().replacingOccurrences(of: "custom.acme", with: "custom.linked").utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(
            at: CustomPackDirectory.url(home: home).appendingPathComponent("linked.json"), withDestinationURL: outside)

        let library = try PackLibraries.current(home: home)
        #expect(library.customDocuments.isEmpty)
        #expect(library.custom.problem(for: PackID(unchecked: "custom.shared"))?.why.contains("chmod go-w") == true)
        #expect(library.custom.problem(for: PackID(unchecked: "custom.linked"))?.why.contains("not a regular file") == true)
    }

    // MARK: - Evaluation

    @Test func enabledCustomPackStops_bundledVerdictsUnchanged_badPackNeverBreaksThem() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try Self.write(Self.acmeJSON(), "acme.json", home: home)
        try Self.write("{ nope", "garbled.json", home: home)
        let set = LiveCompileSet(snapshots: nil, catalog: nil, home: home)

        // Off: the custom rule stops nothing.
        let d1 = try await Self.decide("acme rollback --env prod", set, home: home)
        #expect(d1 == .allow)
        _ = try PacksFacade.enableTightening(home: home, ids: [Self.acme.rawValue])
        let d6 = try await Self.decide("acme rollback --env prod", set, home: home)
        guard case .deny(let deny) = d6 else {
            Issue.record("an enabled custom rule must stop its command")
            return
        }
        #expect(deny.ruleID.rawValue == "custom.acme:prod-rollback")
        let d2 = try await Self.decide("acme rollback --env staging", set, home: home)
        #expect(d2 == .allow)
        let d7 = try await Self.decide("git reset --hard", set, home: home)
        guard case .deny(let git) = d7 else {
            Issue.record("bundled rules still stop beside a custom pack")
            return
        }
        #expect(git.ruleID.rawValue == "core.git:reset-hard")
        let d3 = try await Self.decide("git status", set, home: home)
        #expect(d3 == .allow)
    }

    @Test func editingAnEnabledPack_recompilesBeforeTheNextEvaluate() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try Self.write(Self.acmeJSON(), "acme.json", home: home)
        _ = try PacksFacade.enableTightening(home: home, ids: [Self.acme.rawValue])
        let set = LiveCompileSet(snapshots: nil, catalog: nil, home: home)
        let d4 = try await Self.decide("acme nuke --env prod", set, home: home)
        #expect(d4 == .allow)

        try Self.write(Self.acmeJSON(pattern: #"\bacme\s+(?:rollback|nuke)\s+--env\s+prod\b"#), "acme.json", home: home)
        let d8 = try await Self.decide("acme nuke --env prod", set, home: home)
        guard case .deny = d8 else {
            Issue.record("an edited custom pack must apply without a daemon restart")
            return
        }
        // Breaking it takes its rules out; bundled rules keep working. It is
        // still on, so its last-good keywords stand in (review round 2):
        // its tool stays stopped, fail closed, until the owner fixes it.
        try Self.write("{ nope", "acme.json", home: home)
        let d5 = try await Self.decide("acme nuke --env prod", set, home: home)
        guard case .deny(let standIn) = d5 else {
            Issue.record("a broken enabled pack must fail closed: \(d5)")
            return
        }
        #expect(standIn.ruleID.rawValue == "custom.acme:not-loaded")
        let d9 = try await Self.decide("git reset --hard", set, home: home)
        guard case .deny = d9 else {
            Issue.record("a broken custom pack never breaks bundled rules")
            return
        }
    }

    // MARK: - Review fixes

    @Test func duplicateIDFile_cannotShadowAnEnabledPack_orMoveABundledOne() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try Self.write(Self.acmeJSON(), "acme.json", home: home)
        _ = try PacksFacade.enableTightening(home: home, ids: [Self.acme.rawValue])
        let set = LiveCompileSet(snapshots: nil, catalog: nil, home: home)
        let before = try await Self.decide("acme rollback --env prod", set, home: home)
        guard case .deny = before else {
            Issue.record("the enabled pack stops its command")
            return
        }
        let spoof = Self.acmeJSON(pattern: #"\bacme\s+nothing\b"#)
            .replacingOccurrences(of: #""id": "custom.acme","#, with: #""id": "custom.acme", "id": "custom.aaa","#)
        try Self.write(spoof, "aaa.json", home: home)
        let redis = Self.acmeJSON()
            .replacingOccurrences(of: #""id": "custom.acme","#, with: #""id": "database.redis", "id": "custom.bbb","#)
        try Self.write(redis, "bbb.json", home: home)

        let after = try await Self.decide("acme rollback --env prod", set, home: home)
        guard case .deny(let deny) = after else {
            Issue.record("a file repeating the id key must not shadow custom.acme")
            return
        }
        #expect(deny.ruleID.rawValue == "custom.acme:prod-rollback")
        let library = try PackLibraries.current(home: home)
        #expect(library.customDocuments.map(\.id) == [Self.acme])
        #expect(library.custom.problem(for: PackID(unchecked: "custom.aaa"))?.why == "the key id is written twice in one object")
        #expect(library.index.categories["custom"]?.contains(PackID(unchecked: "database.redis")) != true)
        let list = try PacksFacade.list(home: home)
        #expect(list.packs.first { $0.id.rawValue == "database.redis" }?.isCustom == false)
        #expect(list.packs.filter { $0.id.rawValue == "database.redis" }.count == 1)
        // The enable gate never traps on a repeated id.
        let doubled = PackLibrary(builtInIndex: library.builtInIndex,
                                  custom: CustomPackSet(loaded: library.customDocuments + library.customDocuments))
        try PackEnableCompileGate.assertBlockingPatternsCompile(packIDs: [Self.acme], library: doubled)
    }

    @Test func enabledPackThatTurnsWritableByOthers_keepsStoppingItsCommands() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try Self.write(Self.acmeJSON(), "acme.json", home: home)
        _ = try PacksFacade.enableTightening(home: home, ids: [Self.acme.rawValue])
        let set = LiveCompileSet(snapshots: nil, catalog: nil, home: home)
        let file = CustomPackDirectory.url(home: home).appendingPathComponent("acme.json").path
        try FileManager.default.setAttributes([.posixPermissions: 0o660], ofItemAtPath: file)

        let stopped = try await Self.decide("acme deploy --env staging", set, home: home)
        guard case .deny(let deny) = stopped else {
            Issue.record("an enabled pack that stops loading must fail closed for its tool")
            return
        }
        #expect(deny.ruleID.rawValue == "custom.acme:not-loaded")
        let unrelated = try await Self.decide("ls -la", set, home: home)
        #expect(unrelated == .allow)
        let refused = PacksFacade.refusedEnabledCustomPacks(home: home)
        #expect(refused.map(\.label) == ["custom.acme"])
        #expect(refused.first?.why.contains("chmod go-w") == true)

        // The folder turning writable does the same, for every file in it.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o770], ofItemAtPath: CustomPackDirectory.url(home: home).path)
        let folder = try await Self.decide("acme rollback --env prod", set, home: home)
        guard case .deny(let folderDeny) = folder else {
            Issue.record("a writable packs folder must fail closed for enabled packs: \(folder) \(PackLibraries.scan(home: home).set)")
            return
        }
        #expect(folderDeny.ruleID.rawValue == "custom.acme:not-loaded")
    }

    @Test func refusedEnabledPack_doesNotBlockOtherChanges_andDoctorNamesIt() throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try Self.write(Self.acmeJSON(), "acme.json", home: home)
        _ = try PacksFacade.enableTightening(home: home, ids: [Self.acme.rawValue])
        try Self.write("{ nope", "acme.json", home: home)

        #expect(try PacksFacade.configProblems(home: home).isEmpty)
        try PacksFacade.preflight(home: home, ids: ["database.redis"])
        let enabled = try PacksFacade.enableTightening(home: home, ids: ["database.redis"])
        #expect(enabled.changed.map(\.rawValue) == ["database.redis"])
        #expect(throws: PacksCommandError.customPackRefused(PacksFacade.refusedEnabledCustomPacks(home: home)[0])) {
            try PacksFacade.preflight(home: home, ids: [Self.acme.rawValue])
        }
        try PacksFacade.preflight(home: home, ids: [Self.acme.rawValue], enabling: false)

        let doctor = DoctorSnapshotBuilder.make(
            catalog: try PacksFacade.makeCatalog(home: home), corePacksReady: true, idleExitSeconds: 0, home: home)
        let packs = try #require(doctor.checks.first { $0.id == .packs })
        #expect(packs.status == .warning)
        #expect(packs.message.contains("custom.acme not loaded: not valid JSON"))
        let clean = DoctorSnapshotBuilder.make(
            catalog: try PacksFacade.makeCatalog(home: home), corePacksReady: true, idleExitSeconds: 0, home: try Self.home())
        #expect(clean.checks.first { $0.id == .packs }?.status == .ok)
    }

    // MARK: - Review round 2: the stand-in survives a file rv cannot read back

    @Test(arguments: ["syntax", "oversize", "symlink", "gone"])
    func enabledPack_keepsItsLastGoodKeywords(_ breakage: String) async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try Self.write(Self.acmeJSON(), "acme.json", home: home)
        _ = try PacksFacade.enableTightening(home: home, ids: [Self.acme.rawValue])
        let set = LiveCompileSet(snapshots: nil, catalog: nil, home: home)
        #expect(try await Self.decide("acme status", set, home: home) == .allow)
        let file = CustomPackDirectory.url(home: home).appendingPathComponent("acme.json")
        switch breakage {
        case "syntax": try Self.write("{ nope", "acme.json", home: home)
        case "oversize": try Self.write("{" + String(repeating: " ", count: CustomPackLimits.maxFileBytes) + "}", "acme.json", home: home)
        case "symlink":
            let target = URL(fileURLWithPath: home.rawValue).appendingPathComponent("elsewhere.json")
            try Data(Self.acmeJSON().utf8).write(to: target)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        default: try FileManager.default.removeItem(at: file)
        }

        let stopped = try await Self.decide("acme deploy --env staging", set, home: home)
        guard case .deny(let deny) = stopped else {
            Issue.record("\(breakage): an enabled pack must keep failing closed, got \(stopped)")
            return
        }
        #expect(deny.ruleID.rawValue == "custom.acme:not-loaded")
        #expect(try await Self.decide("ls -la", set, home: home) == .allow)
        let refused = PacksFacade.refusedEnabledCustomPacks(home: home)
        #expect(refused.map(\.label) == ["custom.acme"], "\(breakage)")
        #expect(refused.first?.keywords == ["acme"], "\(breakage)")
        if breakage == "gone" { #expect(refused.first?.why.contains("gone") == true) }
    }

    @Test(.enabled(if: geteuid() != 0, "root lists a folder of any mode"))
    func unreadableFolder_isTheReasonForEachEnabledPack() throws {
        let home = try Self.home()
        let folder = CustomPackDirectory.url(home: home).path
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
            try? FileManager.default.removeItem(atPath: home.rawValue)
        }
        try Self.write(Self.acmeJSON(), "acme.json", home: home)
        try PacksConfigStore.save(PacksConfig(enabled: ["custom.acme"]), home: home)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder)

        #expect(try PacksFacade.configProblems(home: home).isEmpty, "the pack is there: rv cannot read its folder")
        let refused = PacksFacade.refusedEnabledCustomPacks(home: home)
        #expect(refused.map(\.label) == ["custom.acme"])
        #expect(refused.first?.why == "rv cannot read \(folder)")
        let doctor = DoctorSnapshotBuilder.make(
            catalog: try PacksFacade.makeCatalog(home: home), corePacksReady: true, idleExitSeconds: 0, home: home)
        #expect(doctor.checks.first { $0.id == .packs }?.status == .error)
    }

    @Test func doctor_isAnError_whenAnEnabledPackHasNoStandIn() throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        // Never loaded in this process, and its keywords cannot be read.
        try Self.write("{ nope", "bad.json", home: home)
        try PacksConfigStore.save(PacksConfig(enabled: ["custom.bad"]), home: home)
        let doctor = DoctorSnapshotBuilder.make(
            catalog: try PacksFacade.makeCatalog(home: home), corePacksReady: true, idleExitSeconds: 0, home: home)
        let packs = try #require(doctor.checks.first { $0.id == .packs })
        #expect(packs.status == .error)
        #expect(packs.message.contains("custom.bad not loaded: not valid JSON"))
        #expect(packs.message.contains("nothing stands in for it"))
    }

    @Test func writableFolder_reusesRecoveredKeywords_untilAFileChanges() throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try Self.write(Self.acmeJSON(), "acme.json", home: home)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o770], ofItemAtPath: CustomPackDirectory.url(home: home).path)
        let first = PackLibraries.scan(home: home).set
        #expect(first.refused.first?.keywords == ["acme"])
        #expect(PackLibraries.scan(home: home).set == first)
        // A changed file is read again: the keywords follow it.
        try Self.write(Self.acmeJSON().replacingOccurrences(of: #"["acme"]"#, with: #"["acme", "acmectl"]"#),
                       "acme.json", home: home)
        #expect(PackLibraries.scan(home: home).set.refused.first?.keywords == ["acme", "acmectl"])
    }

    // MARK: - rv packs test / rv packs new

    @Test func runExamples_customPack_includesSaferCommand() throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try Self.write(Self.acmeJSON(), "acme.json", home: home)
        let runs = try #require(try PackProbe.current(home: home).runExamples(of: Self.acme))
        #expect(runs.count == 1)
        #expect(runs[0].stops == 1 && runs[0].allows == 2)
        #expect(runs[0].passed)
    }

    @Test func runExamples_failingStopExample_isReported() throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try Self.write(Self.acmeJSON(pattern: #"\bacme\s+nothing\b"#), "acme.json", home: home)
        let runs = try #require(try PackProbe.current(home: home).runExamples(of: Self.acme))
        #expect(runs[0].passed == false)
        #expect(runs[0].failures.first?.label == .stop)
    }

    @Test func scaffold_writesAPassingPackThatStartsOff_andNeverOverwrites() throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let created = try CustomPacksFacade.scaffold(name: "acme_deploy", home: home)
        #expect(created.id.rawValue == "custom.acme_deploy")
        let library = try PackLibraries.current(home: home)
        #expect(library.customDocuments.map(\.id) == [created.id], "\(library.custom.refused)")
        let runs = try #require(try PackProbe.current(home: home).runExamples(of: created.id))
        #expect(runs.allSatisfy { $0.passed } && runs.allSatisfy { $0.hasExamples })
        #expect(try PacksFacade.effectiveIDs(home: home).contains(created.id) == false)
        #expect(throws: CustomPacksFacade.NewPackError.exists(path: created.path)) {
            _ = try CustomPacksFacade.scaffold(name: "acme_deploy", home: home)
        }
        #expect(throws: CustomPacksFacade.NewPackError.invalidName) {
            _ = try CustomPacksFacade.scaffold(name: "Acme-Deploy", home: home)
        }
    }

    @Test func tryFile_validatesAndRunsWithoutInstalling() throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("acme-\(UUID().uuidString).json")
        try Data(Self.acmeJSON().utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let trial = try CustomPacksFacade.tryFile(path: file.path, home: home).get()
        #expect(trial.packID == Self.acme && trial.installed == false)
        #expect(trial.runs.allSatisfy { $0.passed })
        #expect(try PackLibraries.current(home: home).customDocuments.isEmpty)

        try Data(Self.acmeJSON(pattern: "(").utf8).write(to: file)
        guard case .failure(let problem) = try CustomPacksFacade.tryFile(path: file.path, home: home) else {
            Issue.record("a bad regex must be refused")
            return
        }
        #expect(problem.why.contains("pattern does not compile"))
    }

    // MARK: - The folder is rv's own config

    @Test func agentCannotWriteThePacksFolder() {
        let session = EvaluateSession()
        for command in [
            "echo '{}' > ~/.config/rv/packs/evil.json",
            "cp evil.json ~/.config/rv/packs/",
            "tee $HOME/.config/rv/packs/evil.json < x",
            "rm ~/.config/rv/packs/acme.json",
            "rv packs new evil",
        ] {
            let result = session.evaluateWithSemantics(
                EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs))
            #expect(result.decision != .allow, "\(command)")
        }
    }
}
