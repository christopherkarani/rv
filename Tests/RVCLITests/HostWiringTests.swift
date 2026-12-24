import Foundation
import RVDomain
import RVHooks
import RVPresentation
import Testing
@testable import RVCLI

@Test func hostWiring_claudeFileToolMatchersAreWired() throws {
    let bytes = try ClaudeSettingsMerge.merge(
        existingData: nil,
        rvPath: "/usr/local/bin/rv",
        interpreter: "/usr/bin/python3",
        adapterPath: "/tmp/rv-t1/.claude/hooks/rv-guard.py",
        force: false
    ).data

    #expect(
        HostWiring.fileTools(host: .claude, adapterBytes: bytes, companionJSON: nil) == .wired
    )
}

@Test func hostWiring_claudeWiredAdapterWithoutFileToolMatchersIsShellOnly() throws {
    let bytes = try claudeSettings(matchers: [ClaudeSettingsMerge.matcher])

    #expect(
        HostWiring.fileTools(host: .claude, adapterBytes: bytes, companionJSON: nil) == .shellOnly
    )
}

@Test func hostWiring_cursorCompanionFileToolEntryIsWired() throws {
    let companion = try CursorHooksMerge.merge(
        existingData: nil,
        interpreter: "/usr/bin/python3",
        adapterPath: "/tmp/rv-t1/.cursor/hooks/rv-guard.py"
    ).data

    #expect(
        HostWiring.fileTools(
            host: .cursor,
            adapterBytes: Data("{}".utf8),
            companionJSON: companion
        ) == .wired
    )
}

@Test func hostWiring_cursorCompanionWithoutFileToolEntryIsShellOnly() throws {
    let companion = try cursorCompanionWithoutFileToolEntry()

    #expect(
        HostWiring.fileTools(
            host: .cursor,
            adapterBytes: Data("{}".utf8),
            companionJSON: companion
        ) == .shellOnly
    )
}

@Test func hostWiring_cursorMissingCompanionIsShellOnly() {
    #expect(
        HostWiring.fileTools(
            host: .cursor,
            adapterBytes: Data("{}".utf8),
            companionJSON: nil
        ) == .shellOnly
    )
}

@Test func hostWiring_cursorCompanionWithoutWiredAdapterIsNotApplicable() throws {
    let companion = try CursorHooksMerge.merge(
        existingData: nil,
        interpreter: "/usr/bin/python3",
        adapterPath: "/tmp/rv-t1/.cursor/hooks/rv-guard.py"
    ).data

    #expect(
        HostWiring.fileTools(host: .cursor, adapterBytes: nil, companionJSON: companion)
            == .notApplicable
    )
}

@Test func hostWiring_piPackageIsAFileToolDoor() {
    // rv's Pi package guards read/write/edit/grep/find/ls too.
    #expect(HostWiring.fileTools(host: .pi, adapterBytes: Data("index.ts".utf8), companionJSON: nil) == .wired)
    #expect(HostWiring.fileTools(host: .pi, adapterBytes: nil, companionJSON: nil) == .notApplicable)
}

@Test func hostWiring_museHookHasNoMatcher() {
    #expect(HostWiring.fileTools(host: .muse, adapterBytes: Data("{}".utf8), companionJSON: nil) == .wired)
    #expect(HostWiring.fileTools(host: .muse, adapterBytes: nil, companionJSON: nil) == .notApplicable)
}

@Test func hostWiring_openCodeIgnoresBytes() {
    #expect(
        HostWiring.fileTools(
            host: .opencode,
            adapterBytes: Data("not-json".utf8),
            companionJSON: Data("{}".utf8)
        ) == .notApplicable
    )
}

/// The plugins of an earlier rv ask it about the shell only.
@Test(arguments: [HookHost.openclaw, .hermes])
func hostWiring_onlyTheCurrentPluginGuardsFileTools(_ host: HookHost) throws {
    let current = try host.adapterResource().rendered(rvPath: "/usr/local/bin/rv")
    func fileTools(_ text: String?) -> DoctorFileToolsState {
        HostWiring.fileTools(host: host, adapterBytes: text.map { Data($0.utf8) }, companionJSON: nil)
    }
    #expect(fileTools(current) == .wired)
    #expect(fileTools(current + "# an earlier rv's\n") == .shellOnly)
    #expect(fileTools(nil) == .notApplicable)
}

/// Codex runs the script only for the tools `hooks.json` registers it for.
@Test func hostWiring_codexNeedsTheFileToolRegistered() throws {
    let adapter = "/tmp/rv-t1/.codex/hooks/rv-guard.py"
    let current = try CodexHooksMerge.merge(
        existingData: nil, interpreter: "/usr/bin/python3", adapterPath: adapter).data
    let earlier = Data(#"{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"python3 \#(adapter)"}]}]}}"#.utf8)
    func fileTools(_ companion: Data?, adapterBytes: Data? = Data("script".utf8)) -> DoctorFileToolsState {
        HostWiring.fileTools(host: .codex, adapterBytes: adapterBytes, companionJSON: companion)
    }
    #expect(fileTools(current) == .wired)
    #expect(fileTools(earlier) == .shellOnly)
    #expect(fileTools(Data("not json".utf8)) == .shellOnly)
    #expect(fileTools(nil) == .shellOnly)
    #expect(fileTools(current, adapterBytes: nil) == .notApplicable)
}

@Test func hostWiring_fileToolHostsWithNilAdapterBytesAreNotApplicable() {
    #expect(
        HostWiring.fileTools(host: .claude, adapterBytes: nil, companionJSON: nil)
            == .notApplicable
    )
    #expect(
        HostWiring.fileTools(host: .grok, adapterBytes: nil, companionJSON: nil)
            == .notApplicable
    )
}

@Test func hostWiring_applyClaudeCurrentMatchers_fileToolsOnReturnedDataEqualsApplyAndIsWired() throws {
    let rvPath = "/usr/local/bin/rv"
    let adapterPath = "/tmp/rv-t2/.claude/hooks/rv-guard.py"
    let applied = try HostWiring.applyClaude(
        existing: nil,
        rvPath: rvPath,
        interpreter: "/usr/bin/python3",
        adapterPath: adapterPath
    )
    let inspected = HostWiring.fileTools(
        host: .claude,
        adapterBytes: applied.data,
        companionJSON: nil
    )
    #expect(inspected == applied.fileTools)
    #expect(applied.fileTools == .wired)
    let merged = try ClaudeSettingsMerge.merge(
        existingData: nil,
        rvPath: rvPath,
        interpreter: "/usr/bin/python3",
        adapterPath: adapterPath,
        force: false
    )
    #expect(applied.data == merged.data)
    #expect(applied.wrote == merged.wrote)
}

@Test func hostWiring_applyCursorCompanion_fileToolsOnReturnedDataEqualsApplyAndIsWired() throws {
    let adapterPath = "/tmp/rv-t2/.cursor/hooks/rv-guard.py"
    let applied = try HostWiring.applyCursor(existing: nil, interpreter: "/usr/bin/python3", adapterPath: adapterPath)
    let inspected = HostWiring.fileTools(
        host: .cursor,
        adapterBytes: applied.data,
        companionJSON: applied.data
    )
    #expect(inspected == applied.fileTools)
    #expect(applied.fileTools == .wired)
    let merged = try CursorHooksMerge.merge(existingData: nil, interpreter: "/usr/bin/python3", adapterPath: adapterPath)
    #expect(applied.data == merged.data)
    #expect(applied.wrote == merged.wrote)
}

@Test func hostWiring_applyGrokOpenPreToolUse_fileToolsOnReturnedDataEqualsApplyAndIsWired() {
    let rendered = Data(
        """
        {"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"/usr/local/bin/rv hook --host grok","timeout":5}]}]}}
        """.utf8
    )
    let applied = HostWiring.applyGrok(existing: nil, rendered: rendered)
    let inspected = HostWiring.fileTools(
        host: .grok,
        adapterBytes: applied.data,
        companionJSON: nil
    )
    #expect(inspected == applied.fileTools)
    #expect(applied.fileTools == .wired)
    #expect(applied.data == rendered)
    #expect(applied.wrote)
}

private func claudeSettings(matchers: [String]) throws -> Data {
    let root = JSONValue.object([
        ClaudeSettingsMerge.hooksRootKey: .object([
            ClaudeSettingsMerge.preToolUseKey: .array(matchers.map { matcher in
                ClaudeSettingsMerge.rvEntry(
                    rvPath: "/usr/local/bin/rv",
                    interpreter: "/usr/bin/python3",
                    adapterPath: "/tmp/rv-t1/.claude/hooks/rv-guard.py",
                    matcher: matcher
                )
            }),
        ]),
    ])
    return try JSONEncoder().encode(root)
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
