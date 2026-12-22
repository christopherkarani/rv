import Testing
import RVDomain
@testable import RVPacks

@Test func enablement_defaultsAreDayOnePacks() throws {
    let index = try PackRegistry.loadIndex()
    let ids = try PackSet.effectiveOrdered(enabled: [], disabled: [], index: index)
    #expect(PackSet.defaultIDs == dayOnePackIDs)
    #expect(Set(ids) == Set(dayOnePackIDs))
    #expect(ids.contains(.systemDisk))
    #expect(!ids.map(\.rawValue).contains("database.postgresql"))
    #expect(!ids.map(\.rawValue).contains("containers.docker"))
}

@Test func enablement_k8sCategoryAddsThreePlusCore() throws {
    let index = try PackRegistry.loadIndex()
    let ids = try PackSet.effectiveOrdered(enabled: [.category("kubernetes")], disabled: [], index: index)
    let raw = Set(ids.map(\.rawValue))
    #expect(raw.contains("core.git"))
    #expect(raw.contains("kubernetes.kubectl"))
    #expect(raw.contains("kubernetes.helm"))
    #expect(raw.contains("kubernetes.kustomize"))
    #expect(raw.count == 6)
}

@Test func enablement_databaseMinusRedis() throws {
    let index = try PackRegistry.loadIndex()
    let ids = try PackSet.effectiveOrdered(
        enabled: [.category("database")],
        disabled: [.id(PackID(unchecked: "database.redis"))],
        index: index
    )
    let raw = Set(ids.map(\.rawValue))
    #expect(raw.contains("database.sqlite"))
    #expect(!raw.contains("database.redis"))
    #expect(raw.filter { $0.hasPrefix("database.") }.count == 7)
}

/// A retired Windows name left in `[packs]` turns nothing on and breaks
/// nothing: the rest of the selection still applies.
@Test func enablement_retiredWindowsNamesTurnNothingOn() throws {
    let index = try PackRegistry.loadIndex()
    let ids = try PackSet.effectiveOrdered(
        enabled: ["careful_company_running_windows", "careful_company_running_windows.chat", "database"]
            .flatMap { SelectionToken.tokens(from: $0, index: index) },
        disabled: [.id(PackID(rawValue: "database.redis"))],
        index: index
    )
    let raw = Set(ids.map(\.rawValue))
    #expect(raw.contains("database.sqlite"))
    #expect(!raw.contains("database.redis"))
    #expect(!raw.contains { $0.hasPrefix("careful_company_running_windows") })
    #expect(!raw.contains("backup.borg"))
    // 3 day-one + 8 database - 1 disabled = 10
    #expect(ids.count == 10)
}

@Test func enablement_windowsOSPackIsRejected() throws {
    let index = try PackRegistry.loadIndex()
    #expect(throws: PackSetError.unknownID(.id(PackID(unchecked: "windows.filesystem")))) {
        _ = try PackSet.expand(
            [.id(PackID(unchecked: "windows.filesystem"))],
            index: index,
            rejectUnknown: true
        )
    }
}

@Test func enablement_strictGitAndPackageManagers() throws {
    let index = try PackRegistry.loadIndex()
    let ids = try PackSet.effectiveOrdered(
        enabled: [
            .id(PackID(unchecked: "strict_git")),
            .category("package_managers"),
        ],
        disabled: [],
        index: index
    )
    let raw = Set(ids.map(\.rawValue))
    #expect(raw.contains("strict_git"))
    #expect(raw.contains("package_managers"))
}

@Test func enablement_unknownRejectedWhenAsked() throws {
    let index = try PackRegistry.loadIndex()
    #expect(throws: PackSetError.unknownID(.id(PackID(unchecked: "paranoid")))) {
        _ = try PackSet.expand([.id(PackID(unchecked: "paranoid"))], index: index, rejectUnknown: true)
    }
}

@Test func enablement_unknownSkippedByDefault() throws {
    let index = try PackRegistry.loadIndex()
    let expanded = try PackSet.expand(
        [
            .id(PackID(unchecked: "paranoid")),
            .category("nosuchcategory"),
            .preset("nosuchpreset"),
            .id(PackID(unchecked: "strict_git")),
        ],
        index: index,
        rejectUnknown: false
    )
    #expect(expanded == [PackID(unchecked: "strict_git")])
}

@Test func enablement_orderIsTierThenName() throws {
    let index = try PackRegistry.loadIndex()
    let ordered = PackSet.order(
        [
            PackID(unchecked: "system.disk"),
            PackID(unchecked: "core.git"),
            PackID(unchecked: "database.sqlite"),
        ],
        index: index
    )
    #expect(ordered.map(\.rawValue) == ["core.git", "system.disk", "database.sqlite"])
}

@Test func enablement_orderDropsUnknownIDs() {
    let index = PackIndex(
        pinVersion: "0",
        pinTag: "tag",
        pinCommit: "commit",
        packCount: 1,
        defaultEnabled: [],
        categories: ["core": [PackID(unchecked: "core.git")]],
        presets: [:],
        tiers: ["core": 1]
    )
    let ordered = PackSet.order(
        Set([PackID(unchecked: "core.git"), PackID(unchecked: "not.declared")]),
        index: index
    )
    #expect(ordered.map(\.rawValue) == ["core.git"])
}
