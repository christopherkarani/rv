import Foundation
import RVDomain
import Testing
@testable import RVCLI

// MARK: - Shared merge/inspect policy (M1 seam)

/// Per-host case for parameterizing the shared policy over both merge hosts.
private enum SharedMergeHost: CaseIterable, Sendable {
    case claude
    case antigravity

    var descriptor: SettingsMergeDescriptor {
        switch self {
        case .claude:
            ClaudeSettingsMerge.mergeDescriptor
        case .antigravity:
            AntigravityHooksMerge.mergeDescriptor
        }
    }

    var shellMatcher: String {
        switch self {
        case .claude:
            ClaudeSettingsMerge.matcher
        case .antigravity:
            AntigravityHooksMerge.matcher
        }
    }

    var timeout: Int {
        switch self {
        case .claude:
            ClaudeSettingsMerge.timeout
        case .antigravity:
            AntigravityHooksMerge.timeout
        }
    }

    /// Wraps hook-entry fragments into this host's document shape.
    /// `document`, plus rv's SessionStart group where the host has one (B4).
    func wiredDocument(_ entries: String) -> Data {
        switch self {
        case .claude:
            let hook = "{\"hooks\":[{\"type\":\"command\",\"command\":\"RV_BINARY=/r \(adapterLauncher)/usr/bin/python3 -I -S /c/hooks/rv-guard.py\",\"timeout\":\(timeout)}]}"
            return Data("{\"hooks\":{\"PreToolUse\":[\(entries)],\"SessionStart\":[\(hook)]}}".utf8)
        case .antigravity:
            return document(entries)
        }
    }

    func document(_ entries: String) -> Data {
        switch self {
        case .claude:
            Data("{\"hooks\":{\"PreToolUse\":[\(entries)]}}".utf8)
        case .antigravity:
            Data("{\"rv-guard\":{\"enabled\":true,\"PreToolUse\":[\(entries)]}}".utf8)
        }
    }
}

private func currentEntry(matcher: String, timeout: Int) -> String {
    "{\"matcher\":\"\(matcher)\",\"hooks\":[{\"type\":\"command\",\"command\":\"RV_BINARY=/r \(adapterLauncher)/usr/bin/python3 -I -S /c/hooks/rv-guard.py\",\"timeout\":\(timeout)}]}"
}

private func foreignEntry(matcher: String) -> String {
    "{\"matcher\":\"\(matcher)\",\"hooks\":[{\"type\":\"command\",\"command\":\"other\",\"timeout\":1}]}"
}

private func tamperedEntry(matcher: String, timeout: Int) -> String {
    "{\"matcher\":\"\(matcher)\",\"hooks\":[{\"type\":\"command\",\"command\":\"python3 /opt/other/rv-guard.py\",\"timeout\":\(timeout)}]}"
}

@Test func sharedMerge_inspectionMatrix() {
    for host in SharedMergeHost.allCases {
        let descriptor = host.descriptor
        #expect(
            SettingsMergePolicy.inspectionState(of: nil, descriptor: descriptor) == .absentFile,
            "\(host) nil data"
        )
        #expect(
            SettingsMergePolicy.inspectionState(of: Data("not json{".utf8), descriptor: descriptor)
                == .occupied,
            "\(host) malformed data"
        )
        #expect(
            SettingsMergePolicy.inspectionState(of: Data("[]".utf8), descriptor: descriptor) == .occupied,
            "\(host) non-object data"
        )
        #expect(
            SettingsMergePolicy.inspectionState(
                of: host.document(foreignEntry(matcher: host.shellMatcher)),
                descriptor: descriptor
            ) == .absentFile,
            "\(host) foreign hooks"
        )
        #expect(
            SettingsMergePolicy.inspectionState(
                of: host.document(tamperedEntry(matcher: host.shellMatcher, timeout: host.timeout)),
                descriptor: descriptor
            ) == .occupied,
            "\(host) tampered guard"
        )
        #expect(
            SettingsMergePolicy.inspectionState(
                of: host.document(currentEntry(matcher: host.shellMatcher, timeout: host.timeout)),
                descriptor: descriptor
            ) == .outdated,
            "\(host) partial matchers"
        )
        let full = descriptor.matchers.map {
            currentEntry(matcher: $0, timeout: host.timeout)
        }.joined(separator: ",")
        #expect(
            SettingsMergePolicy.inspectionState(of: host.wiredDocument(full), descriptor: descriptor)
                == .wired(bakedPath: "/r"),
            "\(host) full current coverage"
        )
        if descriptor.wiring.sessionStartListKey != nil {
            // B4: without rv's SessionStart group the hello is missing.
            #expect(
                SettingsMergePolicy.inspectionState(of: host.document(full), descriptor: descriptor) == .outdated,
                "\(host) no SessionStart group"
            )
        }
    }
}

@Test func sharedMerge_staleLegacyIsClaudeOnly() {
    let claude = SharedMergeHost.claude
    let stale = "{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"/old/rv hook --host claude\",\"timeout\":10}]}"
    #expect(
        SettingsMergePolicy.inspectionState(
            of: claude.document(stale),
            descriptor: claude.descriptor
        ) == .outdated
    )
    let mixed = stale + "," + tamperedEntry(matcher: "Bash", timeout: 10)
    #expect(
        SettingsMergePolicy.inspectionState(
            of: claude.document(mixed),
            descriptor: claude.descriptor
        ) == .occupied
    )
    let antigravity = SharedMergeHost.antigravity
    let legacyCommand = "/old/rv hook --host claude"
    #expect(
        SettingsMergePolicy.bakedRvPath(in: legacyCommand, descriptor: claude.descriptor) == "/old/rv"
    )
    #expect(
        SettingsMergePolicy.bakedRvPath(in: legacyCommand, descriptor: antigravity.descriptor) == nil
    )
    #expect(ClaudeSettingsMerge.bakedRvPath(in: legacyCommand) == "/old/rv")
    #expect(AntigravityHooksMerge.bakedRvPath(in: legacyCommand) == nil)
    let legacyHook = JSONValue.object([
        "type": .string("command"),
        "command": .string(legacyCommand),
        "timeout": .number(10),
    ])
    #expect(SettingsMergePolicy.isStaleLegacyHook(legacyHook, descriptor: claude.descriptor))
    #expect(
        SettingsMergePolicy.isStaleLegacyHook(legacyHook, descriptor: antigravity.descriptor) == false
    )
    #expect(ClaudeSettingsMerge.isStaleLegacyHook(legacyHook))
}
