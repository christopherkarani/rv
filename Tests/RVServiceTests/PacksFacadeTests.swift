import Foundation
import RVDomain
import Testing
import RVDomain
import RVPolicy
import RVService
import RVPacks

@Suite struct PacksFacadeTests {
    @Test func packsJSON_freshHomeHasDayOneEnabledOfEightyNine() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let snapshot = try PacksFacade.list(home: home)
        #expect(snapshot.totalCount == 89)
        #expect(snapshot.enabledCount == dayOnePackIDs.count)
        #expect(Set(snapshot.packs.filter(\.enabled).map(\.id)) == Set(dayOnePackIDs))
    }

    @Test func enableDatabaseThenDisableRedis() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }

        let enabled = try PacksFacade.enable(home: home, ids: ["database"])
        #expect(enabled.enabledCount == dayOnePackIDs.count + 8)

        let afterRedis = try PacksFacade.disable(home: home, ids: ["database.redis"], by: .testOwner)
        #expect(afterRedis.enabledCount == dayOnePackIDs.count + 7)
        let snapshot = try PacksFacade.list(home: home, enabledOnly: true)
        let ids = Set(snapshot.packs.map(\.id.rawValue))
        #expect(ids.contains("database.sqlite"))
        #expect(!ids.contains("database.redis"))
    }

    @Test func enableCategoryAndUnknownFailsWithoutWrite() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }

        let category = try PacksFacade.enable(home: home, ids: ["kubernetes"])
        #expect(category.enabledCount == dayOnePackIDs.count + 3)

        let before = try PacksConfigStore.load(home: home)

        // The Windows preset is gone: naming it is an unknown name.
        #expect(throws: PacksCommandError.unknownID(.id(PackID(rawValue: "careful_company_running_windows")))) {
            _ = try PacksFacade.enable(home: home, ids: ["careful_company_running_windows"])
        }
        #expect(throws: PacksCommandError.unknownID(.id(PackID(rawValue: "windows.filesystem")))) {
            _ = try PacksFacade.enable(home: home, ids: ["windows.filesystem"])
        }
        #expect(throws: PacksCommandError.unknownID(.id(PackID(unchecked: "paranoid")))) {
            _ = try PacksFacade.enable(home: home, ids: ["paranoid"])
        }
        let after = try PacksConfigStore.load(home: home)
        #expect(before == after)
    }

    @Test func disableAlreadyOffExtraIsNoOp() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let result = try PacksFacade.disable(home: home, ids: ["database.sqlite"], by: .testOwner)
        #expect(result.changed.isEmpty)
        #expect(result.enabledCount == dayOnePackIDs.count)
    }

    @Test func secondEnableIsIdempotent() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        _ = try PacksFacade.enable(home: home, ids: ["database.sqlite"])
        let second = try PacksFacade.enable(home: home, ids: ["database.sqlite"])
        #expect(second.changed.isEmpty)
        #expect(second.enabledCount == dayOnePackIDs.count + 1)
    }

    @Test func enablePreservesNonPacksTomlSections() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let url = PacksConfigStore.configURL(home: home)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try """
        [theme]
        mode = "dark"
        """.write(to: url, atomically: true, encoding: .utf8)

        _ = try PacksFacade.enable(home: home, ids: ["database.sqlite"])
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.contains("[theme]"))
        #expect(text.contains("mode = \"dark\""))
        #expect(text.contains("[packs]"))
        #expect(text.contains("database.sqlite"))
    }

    @Test func effectiveIDs_missingConfigTomlIsDayOne() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        #expect(
            FileManager.default.fileExists(atPath: PacksConfigStore.configURL(home: home).path)
                == false
        )
        #expect(try PacksFacade.effectiveIDs(home: home) == dayOnePackIDs)
    }

    @Test func effectiveIDs_unreadableConfigFailsClosedToEveryPack() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try PacksConfigStore.save(
            PacksConfig(enabled: ["cloud.aws"], disabled: []),
            home: home
        )
        // Invalid UTF-8: the store cannot read it. That must not drop the
        // owner's packs back to day-one.
        try Data([0xFF, 0xFE, 0x5B, 0x70]).write(to: PacksConfigStore.configURL(home: home))
        let ids = try PacksFacade.effectiveIDs(home: home)
        #expect(ids.contains(PackID(rawValue: "cloud.aws")))
        #expect(ids.count == 89)
        let snapshot = try PacksFacade.list(home: home)
        #expect(snapshot.enabledCount == 89)
    }

    @Test func effectiveIDs_permissionDeniedParentFailsClosedToEveryPack() throws {
        let home = try temporaryHome()
        try PacksConfigStore.save(
            PacksConfig(enabled: ["cloud.aws"], disabled: []),
            home: home
        )
        let directory = PacksConfigStore.configURL(home: home).deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: directory.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(atPath: home.rawValue)
        }
        // stat fails with EACCES, not ENOENT: the config exists but cannot be
        // read. That must not read as "no config" (day-one).
        let ids = try PacksFacade.effectiveIDs(home: home)
        #expect(ids.contains(PackID(rawValue: "cloud.aws")))
        #expect(ids.count == 89)
        #expect(throws: PacksConfigError.unreadable) {
            _ = try PacksConfigStore.load(home: home)
        }
    }

    @Test func mutate_unreadableConfigRefusesToOverwrite() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let url = PacksConfigStore.configURL(home: home)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let bytes = Data([0xFF, 0xFE, 0x5B, 0x70])
        try bytes.write(to: url)

        #expect(throws: PacksCommandError.configUnreadable) {
            _ = try PacksFacade.disable(home: home, ids: ["core.git"], by: .testOwner)
        }
        #expect(throws: PacksCommandError.configUnreadable) {
            _ = try PacksFacade.enable(home: home, ids: ["database.sqlite"])
        }
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func effectiveIDs_configTomlExtraPackIsIncluded() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try PacksConfigStore.save(
            PacksConfig(enabled: ["database.sqlite"], disabled: []),
            home: home
        )
        let ids = try PacksFacade.effectiveIDs(home: home)
        #expect(Set(dayOnePackIDs).isSubset(of: Set(ids)))
        #expect(ids.contains(PackID(unchecked: "database.sqlite")))
    }

    @Test func tokenRoundTrip_persistsOperatorStringsVerbatim() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let url = PacksConfigStore.configURL(home: home)

        _ = try PacksFacade.enable(home: home, selections: [
            .category("kubernetes"),
            .category("database"),
            .id(PackID(rawValue: "strict_git")),
        ])
        _ = try PacksFacade.disable(home: home, selections: [.id(PackID(unchecked: "core.git"))], by: .testOwner)

        let text = try String(contentsOf: url, encoding: .utf8)
        let config = PacksConfigStore.parse(text)
        #expect(config.enabled == [
            "database",
            "kubernetes",
            "strict_git",
        ])
        #expect(config.disabled == ["core.git"])

        let snapshot = try PacksFacade.list(home: home)
        let enabled = Set(snapshot.packs.filter(\.enabled).map(\.id.rawValue))
        #expect(enabled.contains("kubernetes.helm"))
        #expect(enabled.contains("database.sqlite"))
        #expect(enabled.contains("strict_git"))
        #expect(!enabled.contains("core.git"))
        // day-one without core.git + kubernetes×3 + database×8 + strict_git
        #expect(snapshot.enabledCount == dayOnePackIDs.count - 1 + 3 + 8 + 1)
        #expect(snapshot.totalCount == 89)
    }

    /// An old `[packs]` line naming a retired Windows pack reads as
    /// nothing, and one naming the preset still turns on the packs it held:
    /// no problem reported, every other change still goes through, and the
    /// rest of the line still applies.
    @Test func retiredWindowsPresetInConfigKeepsItsOtherPacks() throws {
        let home = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        try PacksConfigStore.save(
            PacksConfig(
                enabled: ["careful_company_running_windows", "careful_company_running_windows.chat", "infrastructure.terraform"],
                disabled: ["careful_company_running_windows.upload"]
            ),
            home: home
        )
        #expect(try PacksFacade.configProblems(home: home).isEmpty)
        let ids = Set(try PacksFacade.effectiveIDs(home: home).map(\.rawValue))
        #expect(ids.contains("infrastructure.terraform"))
        #expect(ids.contains { $0.hasPrefix("careful_company_running_windows") } == false)
        for id in ["cloud.aws", "database.postgresql", "secrets.vault", "backup.borg"] { #expect(ids.contains(id), "\(id)") }
        #expect(ids.count == dayOnePackIDs.count + 26 + 1)
        let changed = try PacksFacade.enable(home: home, ids: ["kubernetes.helm"])
        #expect(changed.enabledCount == dayOnePackIDs.count + 26 + 2)
        try PacksFacade.preflight(home: home, ids: ["database.redis"])
        // The owner can still turn it off by its name.
        try PacksFacade.preflight(home: home, ids: ["careful_company_running_windows"], enabling: false)
        let off = try PacksFacade.disable(home: home, ids: ["careful_company_running_windows"], by: .testOwner)
        #expect(off.changed.count == 26)
        #expect(off.enabledCount == dayOnePackIDs.count + 2)
        #expect(try PacksFacade.configProblems(home: home).isEmpty)
    }

    @Test func stringVerbArgsAndTokenArgsAgree() throws {
        let homeA = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: homeA.rawValue) }
        let homeB = try temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: homeB.rawValue) }

        let fromStrings = try PacksFacade.enable(home: homeA, ids: ["kubernetes"])
        let fromTokens = try PacksFacade.enable(home: homeB, selections: [.category("kubernetes")])
        #expect(fromStrings.changed.map(\.rawValue) == fromTokens.changed.map(\.rawValue))
        #expect(fromStrings.enabledCount == fromTokens.enabledCount)
    }
}

private func temporaryHome() throws -> HomeDirectory {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-packs-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return try #require(HomeDirectory(validating: url.path))
}
