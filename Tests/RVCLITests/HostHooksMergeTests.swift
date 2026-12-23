import Foundation
import RVDomain
import Testing
@testable import RVCLI

// MARK: - Byte-exact fresh merges (engine serialization proof)

private let claudeFreshBytes = """
{
  "hooks": {
    "PreToolUse": [
      {
        "hooks": [
          {
            "command": "RV_BINARY=/usr/local/bin/rv \(adapterLauncher)/usr/bin/python3 -I -S /tmp/home/.claude/hooks/rv-guard.py",
            "timeout": 90,
            "type": "command"
          }
        ],
        "matcher": "Bash"
      },
      {
        "hooks": [
          {
            "command": "RV_BINARY=/usr/local/bin/rv \(adapterLauncher)/usr/bin/python3 -I -S /tmp/home/.claude/hooks/rv-guard.py",
            "timeout": 90,
            "type": "command"
          }
        ],
        "matcher": "Read"
      },
      {
        "hooks": [
          {
            "command": "RV_BINARY=/usr/local/bin/rv \(adapterLauncher)/usr/bin/python3 -I -S /tmp/home/.claude/hooks/rv-guard.py",
            "timeout": 90,
            "type": "command"
          }
        ],
        "matcher": "Edit"
      },
      {
        "hooks": [
          {
            "command": "RV_BINARY=/usr/local/bin/rv \(adapterLauncher)/usr/bin/python3 -I -S /tmp/home/.claude/hooks/rv-guard.py",
            "timeout": 90,
            "type": "command"
          }
        ],
        "matcher": "Write"
      },
      {
        "hooks": [
          {
            "command": "RV_BINARY=/usr/local/bin/rv \(adapterLauncher)/usr/bin/python3 -I -S /tmp/home/.claude/hooks/rv-guard.py",
            "timeout": 90,
            "type": "command"
          }
        ],
        "matcher": "Grep"
      },
      {
        "hooks": [
          {
            "command": "RV_BINARY=/usr/local/bin/rv \(adapterLauncher)/usr/bin/python3 -I -S /tmp/home/.claude/hooks/rv-guard.py",
            "timeout": 90,
            "type": "command"
          }
        ],
        "matcher": "Glob"
      },
      {
        "hooks": [
          {
            "command": "RV_BINARY=/usr/local/bin/rv \(adapterLauncher)/usr/bin/python3 -I -S /tmp/home/.claude/hooks/rv-guard.py",
            "timeout": 90,
            "type": "command"
          }
        ],
        "matcher": "NotebookEdit"
      },
      {
        "hooks": [
          {
            "command": "RV_BINARY=/usr/local/bin/rv \(adapterLauncher)/usr/bin/python3 -I -S /tmp/home/.claude/hooks/rv-guard.py",
            "timeout": 90,
            "type": "command"
          }
        ],
        "matcher": "MultiEdit"
      }
    ],
    "SessionStart": [
      {
        "hooks": [
          {
            "command": "RV_BINARY=/usr/local/bin/rv \(adapterLauncher)/usr/bin/python3 -I -S /tmp/home/.claude/hooks/rv-guard.py",
            "timeout": 90,
            "type": "command"
          }
        ]
      }
    ]
  }
}

"""

private let codexFreshBytes = """
{
  "hooks": {
    "PreToolUse": [
      {
        "hooks": [
          {
            "command": "\(adapterLauncher)/usr/bin/python3 -I -S /tmp/home/.codex/hooks/rv-guard.py",
            "statusMessage": "RV",
            "timeout": 18,
            "type": "command"
          }
        ],
        "matcher": "Bash"
      },
      {
        "hooks": [
          {
            "command": "\(adapterLauncher)/usr/bin/python3 -I -S /tmp/home/.codex/hooks/rv-guard.py",
            "statusMessage": "RV",
            "timeout": 18,
            "type": "command"
          }
        ],
        "matcher": "apply_patch"
      }
    ],
    "SessionStart": [
      {
        "hooks": [
          {
            "command": "\(adapterLauncher)/usr/bin/python3 -I -S /tmp/home/.codex/hooks/rv-guard.py",
            "statusMessage": "RV",
            "timeout": 18,
            "type": "command"
          }
        ]
      }
    ]
  }
}

"""

private let cursorFreshBytes = """
{
  "hooks": {
    "beforeReadFile": [
      {
        "command": "\(adapterLauncher)/usr/bin/python3 -I -S /tmp/home/.cursor/hooks/rv-guard.py",
        "failClosed": true,
        "timeout": 18
      }
    ],
    "beforeShellExecution": [
      {
        "command": "\(adapterLauncher)/usr/bin/python3 -I -S /tmp/home/.cursor/hooks/rv-guard.py",
        "failClosed": true,
        "timeout": 18
      }
    ],
    "preToolUse": [
      {
        "command": "\(adapterLauncher)/usr/bin/python3 -I -S /tmp/home/.cursor/hooks/rv-guard.py",
        "failClosed": true,
        "timeout": 18
      }
    ]
  },
  "version": 1
}

"""

@Test func mergeEngine_claudeFreshMergeIsByteExact() throws {
    let merged = try ClaudeSettingsMerge.merge(
        existingData: nil,
        rvPath: "/usr/local/bin/rv",
        interpreter: "/usr/bin/python3",
        adapterPath: "/tmp/home/.claude/hooks/rv-guard.py",
        force: false
    )
    #expect(merged.wrote)
    #expect(merged.data == Data(claudeFreshBytes.utf8))
}

@Test func mergeEngine_codexFreshMergeIsByteExact() throws {
    let merged = try CodexHooksMerge.merge(
        existingData: nil,
        interpreter: "/usr/bin/python3",
        adapterPath: "/tmp/home/.codex/hooks/rv-guard.py"
    )
    #expect(merged.wrote)
    #expect(merged.data == Data(codexFreshBytes.utf8))
}

@Test func mergeEngine_cursorFreshMergeIsByteExact() throws {
    let merged = try CursorHooksMerge.merge(
        existingData: nil,
        interpreter: "/usr/bin/python3",
        adapterPath: "/tmp/home/.cursor/hooks/rv-guard.py"
    )
    #expect(merged.wrote)
    #expect(merged.data == Data(cursorFreshBytes.utf8))
}

// MARK: - Synthetic descriptor behavior (engine tested once)

private let syntheticNested = HostWiringDescriptor(
    layout: .nested(hooksRootKey: "h", listKey: "L"),
    matchers: ["M1", "M2"],
    hookType: "cmd",
    isFingerprintedCommand: { $0.contains("ours") },
    buildEntry: { context, _ in
        HookEntry(command: "run \(context.adapterPath)", timeout: 7, type: "cmd")
    }
)

private let syntheticFlat = HostWiringDescriptor(
    layout: .flat(
        hooksRootKey: "h",
        listKeys: ["A", "B"],
        versionKey: "v",
        schemaVersion: 3
    ),
    matchers: [],
    hookType: nil,
    isFingerprintedCommand: { $0.contains("ours") },
    buildEntry: { context, _ in
        HookEntry(command: "run \(context.adapterPath)", timeout: 7, failClosed: true)
    }
)

private func syntheticContext() -> HookCommandContext {
    HookCommandContext(rvPath: nil, interpreter: "/usr/bin/python3", adapterPath: "/a/ours")
}

@Test func mergeEngine_nestedStripIsIdempotentAndKeepsForeign() throws {
    let existing = Data(
        """
        {"h":{"L":[{"matcher":"M1","hooks":[{"type":"cmd","command":"foreign","timeout":1},{"type":"cmd","command":"old ours","timeout":1}]}]}}
        """.utf8
    )
    let root = try HostHooksMergeEngine.parseRoot(existing)
    let once = HostHooksMergeEngine.stripFingerprinted(from: root, descriptor: syntheticNested)
    let twice = HostHooksMergeEngine.stripFingerprinted(from: once, descriptor: syntheticNested)
    #expect(once == twice)
    let hooks = try #require(once["h"]?["L"]?[0]?["hooks"]?.asArray)
    #expect(hooks.count == 1)
    #expect(hooks[0]["command"]?.string == "foreign")
}

@Test func mergeEngine_nestedMergeAppendsOneEntryPerMatcher() throws {
    let merged = try HostHooksMergeEngine.merge(
        existingData: nil,
        descriptor: syntheticNested,
        context: syntheticContext()
    )
    #expect(merged.wrote)
    let root = try #require(
        JSONSerialization.jsonObject(with: merged.data) as? [String: Any]
    )
    let list = try #require((root["h"] as? [String: Any])?["L"] as? [[String: Any]])
    #expect(list.compactMap { $0["matcher"] as? String } == ["M1", "M2"])
    for entry in list {
        let hooks = try #require(entry["hooks"] as? [[String: Any]])
        #expect(hooks.count == 1)
        #expect(hooks[0]["command"] as? String == "run /a/ours")
    }
}

/// Every group keeps its place: rv's are renewed where they stand, a second
/// one for the same matcher goes, a hook rv shares a group with stays, and
/// what is missing goes last.
@Test func mergeEngine_nestedMergeMovesNoGroup() throws {
    let existing = Data(
        """
        {"h":{"L":[
          {"matcher":"M2","hooks":[{"type":"cmd","command":"old ours","timeout":1}]},
          {"matcher":"M9","hooks":[{"type":"cmd","command":"foreign","timeout":1}]},
          {"matcher":"M2","hooks":[{"type":"cmd","command":"older ours","timeout":1}]},
          {"matcher":"M1","hooks":[{"type":"cmd","command":"theirs","timeout":1},{"type":"cmd","command":"ours too","timeout":1}]}
        ]}}
        """.utf8
    )
    let merged = try HostHooksMergeEngine.merge(
        existingData: existing, descriptor: syntheticNested, context: syntheticContext())
    let root = try JSONDecoder().decode(JSONValue.self, from: merged.data)
    let groups = try #require(root["h"]?["L"]?.asArray).map { group in
        "\(group["matcher"]?.string ?? "-"): "
            + (group["hooks"]?.asArray ?? []).compactMap { $0["command"]?.string }.joined(separator: ", ")
    }
    #expect(groups == ["M2: run /a/ours", "M9: foreign", "M1: theirs", "M1: run /a/ours"])
    let again = try HostHooksMergeEngine.merge(
        existingData: merged.data, descriptor: syntheticNested, context: syntheticContext())
    #expect(again.wrote == false)
}

@Test func mergeEngine_nestedUninstallToNilAndDirtyBit() throws {
    let merged = try HostHooksMergeEngine.merge(
        existingData: nil,
        descriptor: syntheticNested,
        context: syntheticContext()
    )
    #expect(try HostHooksMergeEngine.uninstall(
        existingData: merged.data,
        descriptor: syntheticNested
    ) == nil)
    let again = try HostHooksMergeEngine.merge(
        existingData: merged.data,
        descriptor: syntheticNested,
        context: syntheticContext()
    )
    #expect(again.wrote == false)
    #expect(again.data == merged.data)
}

@Test func mergeEngine_flatMergeAddsVersionAndUninstallVersionOnlyIsNil() throws {
    let merged = try HostHooksMergeEngine.merge(
        existingData: nil,
        descriptor: syntheticFlat,
        context: syntheticContext()
    )
    let root = try #require(
        JSONSerialization.jsonObject(with: merged.data) as? [String: Any]
    )
    #expect(root["v"] as? Int == 3)
    #expect(try HostHooksMergeEngine.uninstall(
        existingData: merged.data,
        descriptor: syntheticFlat
    ) == nil)

    let pinned = Data("{\"v\":9,\"h\":{\"A\":[{\"command\":\"foreign\",\"timeout\":1}]}}".utf8)
    let kept = try HostHooksMergeEngine.merge(
        existingData: pinned,
        descriptor: syntheticFlat,
        context: syntheticContext()
    )
    let keptRoot = try #require(
        JSONSerialization.jsonObject(with: kept.data) as? [String: Any]
    )
    #expect(keptRoot["v"] as? Int == 9)
}

@Test func mergeEngine_willMergeSeesPreStripRoot() throws {
    let existing = Data(
        """
        {"h":{"L":[{"matcher":"M1","hooks":[{"type":"cmd","command":"old ours","timeout":1}]}]}}
        """.utf8
    )
    var seen = 0
    let merged = try HostHooksMergeEngine.merge(
        existingData: existing,
        descriptor: syntheticNested,
        context: syntheticContext(),
        willMerge: { root in
            seen = HostHooksMergeEngine.locateFingerprintedHooks(
                in: root,
                descriptor: syntheticNested
            ).count
        }
    )
    #expect(seen == 1)
    let located = HostHooksMergeEngine.locateFingerprintedHooks(
        in: try HostHooksMergeEngine.parseRoot(merged.data),
        descriptor: syntheticNested
    )
    #expect(located.count == 2)
}

@Test func mergeEngine_locateReportsMatcherAndListKey() throws {
    let claude = try ClaudeSettingsMerge.merge(
        existingData: nil,
        rvPath: "/r",
        interpreter: "/usr/bin/python3",
        adapterPath: "/c/hooks/rv-guard.py",
        force: false
    )
    let claudeLocated = HostHooksMergeEngine.locateFingerprintedHooks(
        in: try HostHooksMergeEngine.parseRoot(claude.data),
        descriptor: ClaudeSettingsMerge.wiringDescriptor
    )
    #expect(Set(claudeLocated.compactMap { $0.matcher }) == Set(ClaudeSettingsMerge.matchers))
    #expect(Set(claudeLocated.map { $0.listKey }) == [ClaudeSettingsMerge.preToolUseKey])

    let cursor = try CursorHooksMerge.merge(existingData: nil, interpreter: "/usr/bin/python3", adapterPath: "/u/rv-guard.py")
    let cursorLocated = HostHooksMergeEngine.locateFingerprintedHooks(
        in: try HostHooksMergeEngine.parseRoot(cursor.data),
        descriptor: CursorHooksMerge.wiringDescriptor
    )
    #expect(cursorLocated.allSatisfy { $0.matcher == nil })
    #expect(Set(cursorLocated.map { $0.listKey }) == [
        CursorHooksMerge.beforeShellKey,
        CursorHooksMerge.beforeReadFileKey,
        CursorHooksMerge.preToolUseKey,
    ])
}

@Test func mergeEngine_hookValueOmitsNilExtras() {
    #expect(
        HostHooksMergeEngine.hookValue(HookEntry(command: "c", timeout: 1))
            == .object(["command": .string("c"), "timeout": .number(1)])
    )
    let full = HostHooksMergeEngine.hookValue(
        HookEntry(command: "c", timeout: 1, type: "t", failClosed: true, statusMessage: "s")
    )
    #expect(full.asObject?.keys.sorted() == ["command", "failClosed", "statusMessage", "timeout", "type"])
}

@Test func mergeEngine_unreadableIsFailClosed() {
    #expect(throws: HostHooksMergeError.unreadable) {
        _ = try HostHooksMergeEngine.merge(
            existingData: Data("[]".utf8),
            descriptor: syntheticNested,
            context: syntheticContext()
        )
    }
    #expect(throws: HostHooksMergeError.unreadable) {
        _ = try HostHooksMergeEngine.uninstall(
            existingData: Data("[]".utf8),
            descriptor: syntheticNested
        )
    }
}

@Test func mergeEngine_malformedBytesAreUnreadable() {
    let malformed = Data("not json{".utf8)
    #expect(throws: HostHooksMergeError.unreadable) {
        _ = try HostHooksMergeEngine.merge(
            existingData: malformed,
            descriptor: syntheticNested,
            context: syntheticContext()
        )
    }
    #expect(throws: HostHooksMergeError.unreadable) {
        _ = try HostHooksMergeEngine.uninstall(
            existingData: malformed,
            descriptor: syntheticNested
        )
    }
    #expect(throws: HostHooksMergeError.unreadable) {
        _ = try HostHooksMergeEngine.parseRoot(malformed)
    }
}

// MARK: - Occupancy + stale-legacy preserved (Claude inspection)

@Test func mergeEngine_claudeInspectionStatesPreserved() {
    #expect(ClaudeSettingsMerge.inspectionState(of: nil) == .absentFile)
    #expect(ClaudeSettingsMerge.inspectionState(of: Data("not json{".utf8)) == .occupied)
    #expect(ClaudeSettingsMerge.inspectionState(of: Data("[]".utf8)) == .occupied)
    let foreign = Data(
        """
        {"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"other","timeout":1}]}]}}
        """.utf8
    )
    #expect(ClaudeSettingsMerge.inspectionState(of: foreign) == .absentFile)
    let stale = Data(
        """
        {"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"/old/rv hook --host claude","timeout":10}]}]}}
        """.utf8
    )
    #expect(ClaudeSettingsMerge.inspectionState(of: stale) == .outdated)
    let bashOnly = Data(
        """
        {"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"RV_BINARY=/r python3 /c/hooks/rv-guard.py","timeout":90}]}]}}
        """.utf8
    )
    #expect(ClaudeSettingsMerge.inspectionState(of: bashOnly) == .outdated)
    let guardForeign = Data(
        """
        {"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"python3 /opt/other/rv-guard.py","timeout":10}]}]}}
        """.utf8
    )
    #expect(ClaudeSettingsMerge.inspectionState(of: guardForeign) == .occupied)
}

@Test func mergeEngine_claudeWiredReportsBakedPath() throws {
    let merged = try ClaudeSettingsMerge.merge(
        existingData: nil,
        rvPath: "/usr/local/bin/rv",
        interpreter: "/usr/bin/python3",
        adapterPath: "/tmp/home/.claude/hooks/rv-guard.py",
        force: false
    )
    #expect(
        ClaudeSettingsMerge.inspectionState(of: merged.data)
            == .wired(bakedPath: "/usr/local/bin/rv")
    )
}

@Test func mergeEngine_claudeForceRewritesOccupied() throws {
    let occupied = Data(
        """
        {"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"python3 /opt/other/rv-guard.py","timeout":10}]}]}}
        """.utf8
    )
    #expect(ClaudeSettingsMerge.inspectionState(of: occupied) == .occupied)
    let merged = try ClaudeSettingsMerge.merge(
        existingData: occupied,
        rvPath: "/r",
        interpreter: "/usr/bin/python3",
        adapterPath: "/c/hooks/rv-guard.py",
        force: true
    )
    #expect(merged.wrote)
    #expect(ClaudeSettingsMerge.inspectionState(of: merged.data) == .wired(bakedPath: "/r"))
}

@Test func mergeEngine_claudeOccupiedWithoutForceThrows() {
    let occupied = Data(
        """
        {"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"python3 /opt/other/rv-guard.py","timeout":10}]}]}}
        """.utf8
    )
    #expect(ClaudeSettingsMerge.inspectionState(of: occupied) == .occupied)
    #expect(throws: ClaudeSettingsMergeError.occupiedWithoutForce) {
        _ = try ClaudeSettingsMerge.merge(
            existingData: occupied,
            rvPath: "/r",
            interpreter: "/usr/bin/python3",
            adapterPath: "/c/hooks/rv-guard.py",
            force: false
        )
    }
}

@Test func mergeEngine_claudeStaleRewritesWithoutForce() throws {
    let stale = Data(
        """
        {"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"/old/rv hook --host claude","timeout":10}]}]}}
        """.utf8
    )
    let merged = try ClaudeSettingsMerge.merge(
        existingData: stale,
        rvPath: "/r",
        interpreter: "/usr/bin/python3",
        adapterPath: "/c/hooks/rv-guard.py",
        force: false
    )
    #expect(merged.wrote)
    #expect(ClaudeSettingsMerge.inspectionState(of: merged.data) == .wired(bakedPath: "/r"))
}

// MARK: - Merge -> uninstall round-trips keep foreign bytes and key order

/// The foreign fixtures below laid out as pretty JSON, in their original key order.
private let claudeForeignPretty = """
{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Bash",
        "hooks": [
          {
            "type": "command",
            "command": "other",
            "timeout": 1
          }
        ]
      }
    ]
  }
}

"""

private let cursorForeignPretty = """
{
  "version": 1,
  "hooks": {
    "beforeShellExecution": [
      {
        "command": "other",
        "timeout": 1
      }
    ]
  }
}

"""

@Test func mergeEngine_roundTripsKeepForeignBytes() throws {
    let claudeForeign = Data(
        """
        {"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"other","timeout":1}]}]}}
        """.utf8
    )
    let claudeMerged = try ClaudeSettingsMerge.merge(
        existingData: claudeForeign,
        rvPath: "/r",
        interpreter: "/usr/bin/python3",
        adapterPath: "/c/hooks/rv-guard.py",
        force: false
    )
    #expect(
        try ClaudeSettingsMerge.uninstall(existingData: claudeMerged.data)
            == Data(claudeForeignPretty.utf8)
    )

    let codexMerged = try CodexHooksMerge.merge(
        existingData: claudeForeign,
        interpreter: "/usr/bin/python3",
        adapterPath: "/x/hooks/rv-guard.py"
    )
    #expect(
        try CodexHooksMerge.uninstall(existingData: codexMerged.data)
            == Data(claudeForeignPretty.utf8)
    )

    let cursorForeign = Data(
        """
        {"version":1,"hooks":{"beforeShellExecution":[{"command":"other","timeout":1}]}}
        """.utf8
    )
    let cursorMerged = try CursorHooksMerge.merge(
        existingData: cursorForeign,
        interpreter: "/usr/bin/python3",
        adapterPath: "/u/rv-guard.py"
    )
    #expect(
        try CursorHooksMerge.uninstall(existingData: cursorMerged.data)
            == Data(cursorForeignPretty.utf8)
    )
}

@Test func mergeEngine_realDescriptorsAreIdempotent() throws {
    let claude = try ClaudeSettingsMerge.merge(
        existingData: nil,
        rvPath: "/r",
        interpreter: "/usr/bin/python3",
        adapterPath: "/c/hooks/rv-guard.py",
        force: false
    )
    #expect(claude.wrote)
    let claudeLocated = HostHooksMergeEngine.locateFingerprintedHooks(
        in: try HostHooksMergeEngine.parseRoot(claude.data),
        descriptor: ClaudeSettingsMerge.wiringDescriptor
    )
    #expect(claudeLocated.count == ClaudeSettingsMerge.matchers.count)
    let claudeAgain = try ClaudeSettingsMerge.merge(
        existingData: claude.data,
        rvPath: "/r",
        interpreter: "/usr/bin/python3",
        adapterPath: "/c/hooks/rv-guard.py",
        force: false
    )
    #expect(claudeAgain.wrote == false)
    #expect(claudeAgain.data == claude.data)

    let codex = try CodexHooksMerge.merge(existingData: nil, interpreter: "/usr/bin/python3", adapterPath: "/x/hooks/rv-guard.py")
    #expect(codex.wrote)
    let codexAgain = try CodexHooksMerge.merge(existingData: codex.data, interpreter: "/usr/bin/python3", adapterPath: "/x/hooks/rv-guard.py")
    #expect(codexAgain.wrote == false)
    #expect(codexAgain.data == codex.data)

    let cursor = try CursorHooksMerge.merge(existingData: nil, interpreter: "/usr/bin/python3", adapterPath: "/u/rv-guard.py")
    #expect(cursor.wrote)
    let cursorAgain = try CursorHooksMerge.merge(existingData: cursor.data, interpreter: "/usr/bin/python3", adapterPath: "/u/rv-guard.py")
    #expect(cursorAgain.wrote == false)
    #expect(cursorAgain.data == cursor.data)
}

@Test func mergeEngine_cursorIdempotentWithForeignHooksAndPinnedVersion() throws {
    let pinned = Data(
        """
        {"version":9,"hooks":{"beforeShellExecution":[{"command":"foreign","timeout":1}],"preToolUse":[{"command":"other","timeout":2}]}}
        """.utf8
    )
    let merged = try CursorHooksMerge.merge(existingData: pinned, interpreter: "/usr/bin/python3", adapterPath: "/u/rv-guard.py")
    #expect(merged.wrote)
    let root = try #require(
        JSONSerialization.jsonObject(with: merged.data) as? [String: Any]
    )
    #expect(root["version"] as? Int == 9)
    let again = try CursorHooksMerge.merge(existingData: merged.data, interpreter: "/usr/bin/python3", adapterPath: "/u/rv-guard.py")
    #expect(again.wrote == false)
    #expect(again.data == merged.data)
}

@Test func mergeEngine_freshUninstallRemovesFile() throws {
    let claude = try ClaudeSettingsMerge.merge(
        existingData: nil,
        rvPath: "/r",
        interpreter: "/usr/bin/python3",
        adapterPath: "/c/hooks/rv-guard.py",
        force: false
    )
    #expect(try ClaudeSettingsMerge.uninstall(existingData: claude.data) == nil)
    let codex = try CodexHooksMerge.merge(existingData: nil, interpreter: "/usr/bin/python3", adapterPath: "/x/rv-guard.py")
    #expect(try CodexHooksMerge.uninstall(existingData: codex.data) == nil)
    let cursor = try CursorHooksMerge.merge(existingData: nil, interpreter: "/usr/bin/python3", adapterPath: "/u/rv-guard.py")
    #expect(try CursorHooksMerge.uninstall(existingData: cursor.data) == nil)
}

@Test func mergeEngine_claudeOldFourMatcherSettingsMigrateIdempotently() throws {
    let legacy = ["Bash", "Read", "Edit", "Write"].map { matcher in
        """
        {"matcher":"\(matcher)","hooks":[{"type":"command","timeout":90,"command":"RV_BINARY=/old/rv python3 /h/hooks/rv-guard.py"}]}
        """
    }.joined(separator: ",")
    let old = Data("{\"hooks\":{\"PreToolUse\":[\(legacy)]}}".utf8)
    let first = try ClaudeSettingsMerge.merge(
        existingData: old, rvPath: "/r", interpreter: "/usr/bin/python3", adapterPath: "/h/hooks/rv-guard.py", force: false
    )
    #expect(first.wrote)
    let located = HostHooksMergeEngine.locateFingerprintedHooks(
        in: try HostHooksMergeEngine.parseRoot(first.data),
        descriptor: ClaudeSettingsMerge.wiringDescriptor
    )
    #expect(located.compactMap(\.matcher) == ClaudeSettingsMerge.matchers)
    #expect(located.count == 8)
    let again = try ClaudeSettingsMerge.merge(
        existingData: first.data, rvPath: "/r", interpreter: "/usr/bin/python3", adapterPath: "/h/hooks/rv-guard.py", force: false
    )
    #expect(again.wrote == false)
    #expect(again.data == first.data)
    let oldRoot = try HostHooksMergeEngine.parseRoot(old)
    #expect(ClaudeSettingsMerge.hasFileToolMatchers(in: oldRoot) == false)
    #expect(ClaudeSettingsMerge.hasFileToolMatchers(in: try HostHooksMergeEngine.parseRoot(first.data)))
}
