import Foundation
import RVDomain
import RVPolicy
import RVPresentation
import Testing
@testable import RVCLI
import RVHooks

private func withInstallationHome(
    _ body: (URL, OwnedPaths) throws -> Void
) throws {
    let home = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-host-inspection-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: home) }
    try body(home, OwnedPaths(home: try #require(HomeDirectory(validating: home.path))))
}

private func writeWiredAdapter(
    host: HookHost,
    destination: String,
    rvPath: String
) throws {
    try FileManager.default.createDirectory(
        atPath: (destination as NSString).deletingLastPathComponent,
        withIntermediateDirectories: true
    )
    if host == .claude {
        let merged = try ClaudeSettingsMerge.merge(
            existingData: nil,
            rvPath: rvPath,
            interpreter: "/usr/bin/python3",
            adapterPath: ClaudeSettingsMerge.adapterPath(settingsPath: destination),
            force: false
        )
        try merged.data.write(to: URL(fileURLWithPath: destination))
    } else if host == .antigravity {
        let merged = try AntigravityHooksMerge.merge(
            existingData: nil,
            rvPath: rvPath,
            interpreter: "/usr/bin/python3",
            adapterPath: AntigravityHooksMerge.adapterPath(hooksPath: destination),
            force: false
        )
        try merged.data.write(to: URL(fileURLWithPath: destination))
    } else if host == .muse {
        let body = try host.adapterResource().rendered(rvPath: rvPath)
        try body.write(toFile: destination, atomically: true, encoding: .utf8)
        // The Muse slot is a pair: the owned hooks file plus the
        // `managed_hooks_path` key. Wired fixtures stage both halves.
        let settings = MuseSettingsMerge.settingsPath(hooksPath: destination)
        let merged = MuseSettingsMerge.merge(
            existingData: Data(#"{"schema_version":1}"#.utf8),
            hooksPath: destination
        )
        try merged.data.write(to: URL(fileURLWithPath: settings))
    } else {
        let body = try host.adapterResource().rendered(rvPath: rvPath)
        try body.write(toFile: destination, atomically: true, encoding: .utf8)
    }
}

@Test(arguments: HookHost.setupSlotOrder)
func hostInstallation_missingIsReadOnly(_ host: HookHost) throws {
    try withInstallationHome { home, paths in
        let before = try FileManager.default.contentsOfDirectory(atPath: home.path)

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: host) == .missing)
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.path) == before)
    }
}

// Muse is excluded: a detected directory without settings.json is
// occupied-by-policy (setup refuses to seed settings it did not create),
// pinned by hostInstallation_museDetectedWithoutSettingsIsOccupied.
@Test(arguments: HookHost.setupSlotOrder.filter { $0 != .muse })
func hostInstallation_detectedWithoutOwnedFileIsAbsentFile(_ host: HookHost) throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: host)
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: host) == .absentFile)
        #expect(FileManager.default.fileExists(atPath: owned.destination) == false)
    }
}

@Test(arguments: HookHost.setupSlotOrder)
func hostInstallation_foreignOwnedBytesAreOccupiedAndUnchanged(_ host: HookHost) throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: host)
        let foreign = Data([0xFF, 0x00, 0x41])
        try FileManager.default.createDirectory(
            atPath: (owned.destination as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try foreign.write(to: URL(fileURLWithPath: owned.destination))

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: host) == .occupied)
        #expect(try Data(contentsOf: URL(fileURLWithPath: owned.destination)) == foreign)
    }
}

@Test func hostInstallation_claudeStaleLegacyCommandIsBrokenNotOccupied() throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: .claude)
        let stale = """
        {
          "hooks": {
            "PreToolUse": [
              {
                "matcher": "Bash",
                "hooks": [
                  { "type": "command", "command": "/old/rv hook --host claude", "timeout": 10 }
                ]
              }
            ]
          }
        }
        """
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try stale.write(toFile: owned.destination, atomically: true, encoding: .utf8)

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .claude) == .broken)
        #expect(snapshot.state(for: .claude) != .occupied)
        #expect(try String(contentsOfFile: owned.destination, encoding: .utf8) == stale)
    }
}

@Test func hostInstallation_antigravityForeignGuardIsOccupied() throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: .antigravity)
        let occupied = """
        {
          "rv-guard": {
            "enabled": true,
            "PreToolUse": [
              {
                "matcher": "run_command",
                "hooks": [
                  { "type": "command", "command": "python3 /opt/other/rv-guard.py", "timeout": 10 }
                ]
              }
            ]
          }
        }
        """
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: (owned.destination as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try occupied.write(toFile: owned.destination, atomically: true, encoding: .utf8)

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .antigravity) == .occupied)
        #expect(try String(contentsOfFile: owned.destination, encoding: .utf8) == occupied)
    }
}

@Test func hostInstallation_antigravityForeignJSONWithoutFingerprintIsAbsentFile() throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: .antigravity)
        let foreign = """
        {
          "other-hook": {
            "enabled": true,
            "PreToolUse": [
              {
                "matcher": "run_command",
                "hooks": [
                  { "type": "command", "command": "other-guard evaluate", "timeout": 10 }
                ]
              }
            ]
          }
        }
        """
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: (owned.destination as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try foreign.write(toFile: owned.destination, atomically: true, encoding: .utf8)

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .antigravity) == .absentFile)
        #expect(try String(contentsOfFile: owned.destination, encoding: .utf8) == foreign)
    }
}

@Test func hostInstallation_antigravityShellOnlyIsBrokenNotOccupied() throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: .antigravity)
        let shellOnly = """
        {
          "rv-guard": {
            "enabled": true,
            "PreToolUse": [
              {
                "matcher": "run_command",
                "hooks": [
                  { "type": "command", "command": "RV_BINARY=/r python3 /c/hooks/rv-guard.py", "timeout": 10 }
                ]
              }
            ]
          }
        }
        """
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: (owned.destination as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try shellOnly.write(toFile: owned.destination, atomically: true, encoding: .utf8)

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .antigravity) == .broken)
        #expect(try String(contentsOfFile: owned.destination, encoding: .utf8) == shellOnly)
    }
}

@Test func hostInstallation_wiredAntigravityMergeIsFileToolWired() throws {
    try withInstallationHome { home, paths in
        let executable = try makeWiredMissPath(home: home)
        try FileManager.default.createDirectory(
            atPath: paths.antigravityDirectory,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: (paths.antigravityHooksJSON as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try writeWiredAdapter(
            host: .antigravity,
            destination: paths.hostAdapter(for: .antigravity).destination,
            rvPath: executable.path
        )

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .antigravity) == .wired)
        #expect(snapshot.fileTools(for: .antigravity) == .wired)
    }
}

@Test func hostInstallation_claudeForeignGuardIsOccupied() throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: .claude)
        let occupied = """
        {
          "hooks": {
            "PreToolUse": [
              {
                "matcher": "Bash",
                "hooks": [
                  { "type": "command", "command": "python3 /opt/other/rv-guard.py", "timeout": 10 }
                ]
              }
            ]
          }
        }
        """
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: (owned.destination as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try occupied.write(toFile: owned.destination, atomically: true, encoding: .utf8)

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .claude) == .occupied)
        #expect(try String(contentsOfFile: owned.destination, encoding: .utf8) == occupied)
    }
}

@Test func hostInstallation_claudeForeignJSONWithoutFingerprintIsAbsentFile() throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: .claude)
        let foreign = """
        {
          "hooks": {
            "PreToolUse": [
              {
                "matcher": "Bash",
                "hooks": [
                  { "type": "command", "command": "other-guard evaluate", "timeout": 5 }
                ]
              }
            ]
          }
        }
        """
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: (owned.destination as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try foreign.write(toFile: owned.destination, atomically: true, encoding: .utf8)

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .claude) == .absentFile)
        #expect(try String(contentsOfFile: owned.destination, encoding: .utf8) == foreign)
    }
}

@Test(arguments: HookHost.setupSlotOrder)
func hostInstallation_symlinkAtOwnedNameIsOccupiedWithoutFollowing(_ host: HookHost) throws {
    try withInstallationHome { home, paths in
        let owned = paths.hostAdapter(for: host)
        let target = home.appendingPathComponent("foreign-adapter")
        try "foreign".write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(
            atPath: (owned.destination as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            atPath: owned.destination,
            withDestinationPath: target.path
        )

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: host) == .occupied)
        #expect(try String(contentsOf: target, encoding: .utf8) == "foreign")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: owned.destination) == target.path)
    }
}

@Test(arguments: HookHost.setupSlotOrder)
func hostInstallation_danglingSymlinkAtOwnedNameIsOccupied(_ host: HookHost) throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: host)
        try FileManager.default.createDirectory(
            atPath: (owned.destination as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            atPath: owned.destination,
            withDestinationPath: "/nonexistent/foreign-adapter"
        )

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: host) == .occupied)
        #expect(
            try FileManager.default.destinationOfSymbolicLink(atPath: owned.destination)
                == "/nonexistent/foreign-adapter"
        )
    }
}

@Test(arguments: HookHost.setupSlotOrder)
func hostInstallation_currentResourceWithMissingExecutableIsBroken(_ host: HookHost) throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: host)
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try writeWiredAdapter(host: host, destination: owned.destination, rvPath: "/nonexistent/rv")

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: host) == .broken)
        #expect(snapshot.state(for: host) != .wired)
    }
}

@Test(arguments: HookHost.setupSlotOrder)
func hostInstallation_currentResourceWithNonExecutableRvCliIsBrokenNotWired(_ host: HookHost) throws {
    try withInstallationHome { home, paths in
        let owned = paths.hostAdapter(for: host)
        let executable = home.appendingPathComponent("bin/rv")
        try makeExecutable(executable)
        try writeNonExecutableSiblingCli(nextTo: executable)
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try writeWiredAdapter(host: host, destination: owned.destination, rvPath: executable.path)

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: host) == .broken)
        #expect(snapshot.state(for: host) != .wired)
    }
}

@Test(arguments: HookHost.setupSlotOrder)
func hostInstallation_currentResourceWithMissingRvCliIsBrokenNotWired(_ host: HookHost) throws {
    try withInstallationHome { home, paths in
        let owned = paths.hostAdapter(for: host)
        let executable = home.appendingPathComponent("bin/rv")
        try makeExecutable(executable)
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try writeWiredAdapter(host: host, destination: owned.destination, rvPath: executable.path)

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: host) == .broken)
        #expect(snapshot.state(for: host) != .wired)
    }
}

@Test(arguments: HookHost.setupSlotOrder)
func hostInstallation_currentResourceWithExecutableIsWired(_ host: HookHost) throws {
    try withInstallationHome { home, paths in
        let owned = paths.hostAdapter(for: host)
        let executable = try makeWiredMissPath(home: home)
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try writeWiredAdapter(host: host, destination: owned.destination, rvPath: executable.path)

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: host) == .wired)
    }
}

@Test func hostInstallation_museDetectedWithoutSettingsIsOccupied() throws {
    try withInstallationHome { home, paths in
        let owned = paths.hostAdapter(for: .muse)
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        let before = try FileManager.default.contentsOfDirectory(atPath: home.path)

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        // No settings.json to merge into: setup refuses to seed it.
        #expect(snapshot.state(for: .muse) == .occupied)
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.path) == before)
    }
}

@Test func hostInstallation_museForeignKeyIsOccupiedAndUnchanged() throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: .muse)
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try writeWiredAdapter(host: .muse, destination: owned.destination, rvPath: "/nonexistent/rv")
        let settings = MuseSettingsMerge.settingsPath(hooksPath: owned.destination)
        let foreign = Data(#"{"schema_version":1,"managed_hooks_path":"/other/hooks.json"}"#.utf8)
        try foreign.write(to: URL(fileURLWithPath: settings))

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .muse) == .occupied)
        #expect(try Data(contentsOf: URL(fileURLWithPath: settings)) == foreign)
    }
}

@Test func hostInstallation_museMalformedSettingsIsOccupied() throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: .muse)
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try writeWiredAdapter(host: .muse, destination: owned.destination, rvPath: "/nonexistent/rv")
        let settings = MuseSettingsMerge.settingsPath(hooksPath: owned.destination)
        try Data("not-json".utf8).write(to: URL(fileURLWithPath: settings))

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .muse) == .occupied)
    }
}

@Test func hostInstallation_museMissingKeyIsBrokenRepair() throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: .muse)
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try writeWiredAdapter(host: .muse, destination: owned.destination, rvPath: "/nonexistent/rv")
        let settings = MuseSettingsMerge.settingsPath(hooksPath: owned.destination)
        try Data(#"{"schema_version":1}"#.utf8).write(to: URL(fileURLWithPath: settings))

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        // Owned file current but unpointed: setup merges the key.
        #expect(snapshot.state(for: .muse) == .broken)
    }
}

@Test func hostInstallation_museAbsentOwnedFileWithKeylessSettingsIsAbsentFile() throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: .muse)
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        let settings = MuseSettingsMerge.settingsPath(hooksPath: owned.destination)
        try Data(#"{"schema_version":1}"#.utf8).write(to: URL(fileURLWithPath: settings))

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .muse) == .absentFile)
        #expect(FileManager.default.fileExists(atPath: owned.destination) == false)
    }
}

@Test func hostInstallation_museSymlinkedSettingsIsOccupiedWithoutFollowing() throws {
    try withInstallationHome { home, paths in
        let owned = paths.hostAdapter(for: .muse)
        let target = home.appendingPathComponent("foreign-settings.json")
        try Data(#"{"schema_version":1}"#.utf8).write(to: target)
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            atPath: MuseSettingsMerge.settingsPath(hooksPath: owned.destination),
            withDestinationPath: target.path
        )

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .muse) == .occupied)
    }
}

/// Muse's hook has no matcher, so rv hears its file tools too.
@Test func hostInstallation_museWiredHookGuardsFileTools() throws {
    try withInstallationHome { home, paths in
        let owned = paths.hostAdapter(for: .muse)
        let executable = try makeWiredMissPath(home: home)
        try FileManager.default.createDirectory(
            atPath: owned.detectionDirectory,
            withIntermediateDirectories: true
        )
        try writeWiredAdapter(host: .muse, destination: owned.destination, rvPath: executable.path)

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .muse) == .wired)
        #expect(snapshot.fileTools(for: .muse) == .wired)
    }
}

@Test func hostInstallation_fileToolsNotApplicableWhenMissing() throws {
    try withInstallationHome { _, paths in
        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )
        #expect(snapshot.fileTools(for: .grok) == .notApplicable)
        #expect(snapshot.fileTools(for: .claude) == .notApplicable)
        #expect(snapshot.fileTools(for: .cursor) == .notApplicable)
        #expect(snapshot.fileTools(for: .pi) == .notApplicable)
    }
}

@Test func hostInstallation_wiredGrokTemplateIsFileToolWired() throws {
    try withInstallationHome { home, paths in
        let executable = try makeWiredMissPath(home: home)
        try FileManager.default.createDirectory(
            atPath: paths.grokDirectory,
            withIntermediateDirectories: true
        )
        try writeWiredAdapter(
            host: .grok,
            destination: paths.hostAdapter(for: .grok).destination,
            rvPath: executable.path
        )

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .grok) == .wired)
        #expect(snapshot.fileTools(for: .grok) == .wired)
        #expect(snapshot.fileTools(for: .pi) == .notApplicable)
    }
}

@Test func grokHookInspect_openPreToolUseIsFileToolDoor() throws {
    let rendered = try HookHost.grok.adapterResource().rendered(rvPath: "/usr/local/bin/rv")
    #expect(GrokHookInspect.hasFileToolDoor(in: Data(rendered.utf8)))
}

@Test func grokHookInspect_matcherIsNotFileToolDoor() throws {
    let body = try grokBodyWithMatcher(rvPath: "/usr/local/bin/rv", matcher: "Bash")
    #expect(GrokHookInspect.hasFileToolDoor(in: Data(body.utf8)) == false)
}

@Test func hostInstallation_wiredGrokBytesWithMatcherAreShellOnly() throws {
    try withInstallationHome { _, paths in
        let body = try grokBodyWithMatcher(rvPath: "/usr/local/bin/rv", matcher: "Bash")
        let installation = HostAdapterInstallation.wired(
            path: paths.hostAdapter(for: .grok),
            existingData: Data(body.utf8)
        )
        #expect(installation.fileTools() == .shellOnly)
    }
}

@Test func hostInstallation_wiredClaudeMergeIsFileToolWired() throws {
    try withInstallationHome { home, paths in
        let executable = try makeWiredMissPath(home: home)
        try FileManager.default.createDirectory(
            atPath: paths.claudeDirectory,
            withIntermediateDirectories: true
        )
        try writeWiredAdapter(
            host: .claude,
            destination: paths.hostAdapter(for: .claude).destination,
            rvPath: executable.path
        )

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .claude) == .wired)
        #expect(snapshot.fileTools(for: .claude) == .wired)
    }
}

/// Codex asks rv only about the tools its `hooks.json` names: without the
/// file tool there, setup has something to put back.
@Test func hostInstallation_codexWithoutTheFileToolEntryNeedsSetup() throws {
    try withInstallationHome { home, paths in
        let executable = try makeWiredMissPath(home: home)
        try FileManager.default.createDirectory(atPath: paths.codexDirectory, withIntermediateDirectories: true)
        try writeWiredAdapter(
            host: .codex, destination: paths.hostAdapter(for: .codex).destination, rvPath: executable.path)
        func state(_ hooks: Data) throws -> DoctorHostState {
            try hooks.write(to: URL(fileURLWithPath: paths.codexHooksJSON))
            return try HostAdapterInstallation.inspect(paths: paths, pathEntries: [], fileManager: .default)
                .state(for: .codex)
        }
        let whole = try CodexHooksMerge.merge(
            existingData: nil, interpreter: "/usr/bin/python3", adapterPath: paths.codexHook).data
        #expect(try state(whole) == .wired)
        let text = String(decoding: whole, as: UTF8.self)
        #expect(text.contains(#""apply_patch""#))
        #expect(try state(Data(text.replacing(#""apply_patch""#, with: #""another_tool""#).utf8)) == .broken)
    }
}

@Test func hostInstallation_wiredCursorAdapterWithoutHooksJSONIsShellOnly() throws {
    try withInstallationHome { home, paths in
        let executable = try makeWiredMissPath(home: home)
        try FileManager.default.createDirectory(
            atPath: paths.cursorDirectory,
            withIntermediateDirectories: true
        )
        try writeWiredAdapter(
            host: .cursor,
            destination: paths.hostAdapter(for: .cursor).destination,
            rvPath: executable.path
        )

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .cursor) == .wired)
        #expect(snapshot.fileTools(for: .cursor) == .shellOnly)
    }
}

@Test func hostInstallation_fileToolsEqualsHostWiringOnSameBytes() throws {
    let bytes = try ClaudeSettingsMerge.merge(
        existingData: nil,
        rvPath: "/usr/local/bin/rv",
        interpreter: "/usr/bin/python3",
        adapterPath: "/tmp/rv-t1/.claude/hooks/rv-guard.py",
        force: false
    ).data
    let installation = HostAdapterInstallation.wired(
        path: OwnedHostAdapterPath(
            host: .claude,
            detectionDirectory: "/tmp/rv-t1/.claude",
            executableName: "claude",
            destination: "/tmp/rv-t1/.claude/settings.json"
        ),
        existingData: bytes
    )

    #expect(
        installation.fileTools()
            == HostWiring.fileTools(host: .claude, adapterBytes: bytes, companionJSON: nil)
    )
}

@Test func hostInstallation_wiredCursorCompanionWithoutFileToolEntryIsShellOnly() throws {
    let companion = try cursorCompanionWithoutFileToolEntry()
    let snapshot = cursorFileToolsSnapshot(
        cursor: .wired(
            path: OwnedHostAdapterPath(
                host: .cursor,
                detectionDirectory: "/tmp/rv-t1/.cursor",
                executableName: "cursor",
                destination: "/tmp/rv-t1/.cursor/hooks/rv-guard.py"
            ),
            existingData: Data("{}".utf8)
        ),
        cursorHooksJSON: companion
    )

    #expect(snapshot.fileTools(for: .cursor) == .shellOnly)
}

@Test func hostInstallation_wiredCursorCompanionWithFileToolEntryIsWired() throws {
    let companion = try CursorHooksMerge.merge(
        existingData: nil,
        interpreter: "/usr/bin/python3",
        adapterPath: "/tmp/rv-t1/.cursor/hooks/rv-guard.py"
    ).data
    let snapshot = cursorFileToolsSnapshot(
        cursor: .wired(
            path: OwnedHostAdapterPath(
                host: .cursor,
                detectionDirectory: "/tmp/rv-t1/.cursor",
                executableName: "cursor",
                destination: "/tmp/rv-t1/.cursor/hooks/rv-guard.py"
            ),
            existingData: Data("{}".utf8)
        ),
        cursorHooksJSON: companion
    )

    #expect(snapshot.fileTools(for: .cursor) == .wired)
}

@Test func hostInstallation_wiredCursorWithPreToolUseIsFileToolWired() throws {
    try withInstallationHome { home, paths in
        let executable = try makeWiredMissPath(home: home)
        try FileManager.default.createDirectory(
            atPath: paths.cursorDirectory,
            withIntermediateDirectories: true
        )
        try writeWiredAdapter(
            host: .cursor,
            destination: paths.hostAdapter(for: .cursor).destination,
            rvPath: executable.path
        )
        let merged = try CursorHooksMerge.merge(
            existingData: nil,
            interpreter: "/usr/bin/python3",
            adapterPath: paths.cursorHook
        )
        try merged.data.write(to: URL(fileURLWithPath: paths.cursorHooksJSON))

        let snapshot = try HostAdapterInstallation.inspect(
            paths: paths,
            pathEntries: [],
            fileManager: .default
        )

        #expect(snapshot.state(for: .cursor) == .wired)
        #expect(snapshot.fileTools(for: .cursor) == .wired)
    }
}

private func makeWiredMissPath(home: URL) throws -> URL {
    let rv = home.appendingPathComponent("bin/rv")
    try makeExecutable(rv)
    try makeExecutable(home.appendingPathComponent("bin/rv-cli"))
    return rv
}

private func writeNonExecutableSiblingCli(nextTo rv: URL) throws {
    let cli = rv.deletingLastPathComponent().appendingPathComponent("rv-cli")
    try FileManager.default.createDirectory(
        at: cli.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )
    try "not-exec".write(to: cli, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o644],
        ofItemAtPath: cli.path
    )
}

private func cursorFileToolsSnapshot(
    cursor: HostAdapterInstallation,
    cursorHooksJSON: Data?
) -> HostAdapterInstallationSnapshot {
    func missing(_ host: HookHost) -> HostAdapterInstallation {
        .missing(
            OwnedHostAdapterPath(
                host: host,
                detectionDirectory: "/tmp/rv-t1/\(host.rawValue)",
                executableName: host.rawValue,
                destination: "/tmp/rv-t1/\(host.rawValue)/adapter"
            )
        )
    }
    return HostAdapterInstallationSnapshot(
        grok: missing(.grok),
        pi: missing(.pi),
        openCode: missing(.opencode),
        claude: missing(.claude),
        openClaw: missing(.openclaw),
        hermes: missing(.hermes),
        codex: missing(.codex),
        cursor: cursor,
        antigravity: missing(.antigravity),
        muse: missing(.muse),
        cursorHooksJSON: cursorHooksJSON
    )
}

private func cursorCompanionWithoutFileToolEntry() throws -> Data {
    let adapterPath = "/tmp/rv-t1/.cursor/hooks/rv-guard.py"
    let root = JSONValue.object([
        CursorHooksMerge.versionKey: .number(Double(CursorHooksMerge.schemaVersion)),
        CursorHooksMerge.hooksRootKey: .object([
            CursorHooksMerge.beforeShellKey: .array([CursorHooksMerge.rvEntry(interpreter: "/usr/bin/python3", adapterPath: adapterPath)]),
        ]),
    ])
    return try JSONEncoder().encode(root)
}

private func grokBodyWithMatcher(rvPath: String, matcher: String) throws -> String {
    let rendered = try HookHost.grok.adapterResource().rendered(rvPath: rvPath)
    let needle = "      {\n        \"hooks\":"
    let insert = "      {\n        \"matcher\": \"\(matcher)\",\n        \"hooks\":"
    let replaced = rendered.replacingOccurrences(of: needle, with: insert)
    try #require(replaced != rendered)
    return replaced
}

/// 18 Dec on Chris's Mac: after an upgrade changed the Pi and OpenCode
/// templates, setup called rv's own older files "another tool's hook" and
/// left both agents unguarded. An earlier rv's adapter is rv's to repair.
@Test(arguments: [HookHost.pi, .opencode])
func hostInstallation_anEarlierRvsAdapterIsRepairedNotOccupied(_ host: HookHost) throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: host)
        try FileManager.default.createDirectory(atPath: owned.detectionDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: (owned.destination as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let earlier = try host.adapterResource().rendered(rvPath: "/Users/someone/.local/bin/rv")
            + "\n// a line an older rv had and this one doesn't\n"
        try earlier.write(toFile: owned.destination, atomically: true, encoding: .utf8)

        let snapshot = try HostAdapterInstallation.inspect(paths: paths, pathEntries: [], fileManager: .default)

        #expect(snapshot.state(for: host) == .broken)
        #expect(try String(contentsOfFile: owned.destination, encoding: .utf8) == earlier)
    }
}

/// An earlier rv's adapter whose rv still runs still guards: wired, so
/// doctor proves it and setup refreshes it (18 Dec: a newer doctor called
/// the installed rv's own hooks lost).
@Test(arguments: [HookHost.pi, .opencode])
func hostInstallation_anEarlierRvsWorkingAdapterIsWired(_ host: HookHost) throws {
    try withInstallationHome { home, paths in
        let bin = home.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in ["rv", "rv-cli"] {
            let file = bin.appendingPathComponent(name).path
            try "#!/bin/sh\n".write(toFile: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file)
        }
        let owned = paths.hostAdapter(for: host)
        try FileManager.default.createDirectory(atPath: owned.detectionDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: (owned.destination as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let earlier = try host.adapterResource().rendered(rvPath: bin.appendingPathComponent("rv").path)
            + "\n// a line an older rv had and this one doesn't\n"
        try earlier.write(toFile: owned.destination, atomically: true, encoding: .utf8)

        let snapshot = try HostAdapterInstallation.inspect(paths: paths, pathEntries: [], fileManager: .default)

        #expect(snapshot.state(for: host) == .wired)
        #expect(snapshot.installation(for: host).wouldWrite(force: false))
    }
}

/// A file at rv's adapter path without rv's own rv-binary line is still
/// another tool's: setup leaves it unless told `--force`.
@Test(arguments: [HookHost.pi, .opencode])
func hostInstallation_aFileWithoutRvsLineStaysOccupied(_ host: HookHost) throws {
    try withInstallationHome { _, paths in
        let owned = paths.hostAdapter(for: host)
        try FileManager.default.createDirectory(atPath: owned.detectionDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            atPath: (owned.destination as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let foreign = "export const Other = async () => ({});\nconst RV_BINARY = process.env.RV;\n"
        try foreign.write(toFile: owned.destination, atomically: true, encoding: .utf8)

        let snapshot = try HostAdapterInstallation.inspect(paths: paths, pathEntries: [], fileManager: .default)

        #expect(snapshot.state(for: host) == .occupied)
    }
}
