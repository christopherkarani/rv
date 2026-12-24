import Foundation
import RVDomain
import Testing
@testable import RVCLI

@Test func codexHooksMerge_registersTheShellAndTheFileTool() throws {
    let adapter = "/tmp/home/.codex/hooks/rv-guard.py"
    let merged = try CodexHooksMerge.merge(existingData: nil, interpreter: "/usr/bin/python3", adapterPath: adapter)
    #expect(merged.wrote)
    let root = try #require(JSONSerialization.jsonObject(with: merged.data) as? [String: Any])
    let hooksRoot = try #require(root["hooks"] as? [String: Any])
    let pre = try #require(hooksRoot["PreToolUse"] as? [[String: Any]])
    #expect(pre.compactMap { $0["matcher"] as? String } == ["Bash", "apply_patch"])
    for group in pre {
        let inner = try #require(group["hooks"] as? [[String: Any]])
        #expect(inner.count == 1)
        #expect(inner[0]["type"] as? String == "command")
        #expect(inner[0]["command"] as? String == "\(adapterLauncher)/usr/bin/python3 -I -S \(adapter)")
        #expect(inner[0]["timeout"] as? Int == 18)
        #expect(inner[0]["statusMessage"] as? String == "RV")
    }
}

/// Codex keeps a person's trust in a hook by its place in the file. What an
/// earlier rv registered stays where it is, another tool's hook after it
/// too, and the file tool's hook goes last.
@Test func codexHooksMerge_anUpgradeMovesNoHook() throws {
    let adapter = "/opt/rv-home/.codex/hooks/rv-guard.py"
    func command(_ text: String) -> String { #"{"type":"command","command":"\#(text)","timeout":18}"# }
    let existing = """
    {"hooks":{"PreToolUse":[
      {"matcher":"Bash","hooks":[\(command("python3 \(adapter)"))]},
      {"matcher":"Bash","hooks":[\(command("other-guard evaluate"))]}
    ]}}
    """
    let merged = try CodexHooksMerge.merge(
        existingData: Data(existing.utf8), interpreter: "/usr/bin/python3", adapterPath: adapter)
    let root = try JSONDecoder().decode(JSONValue.self, from: merged.data)
    let groups = try #require(root["hooks"]?["PreToolUse"]?.asArray)
    let rv = "\(adapterLauncher)/usr/bin/python3 -I -S \(adapter)"
    #expect(groups.map { $0["matcher"]?.string } == ["Bash", "Bash", "apply_patch"])
    #expect(groups.map { $0["hooks"]?[0]?["command"]?.string } == [rv, "other-guard evaluate", rv])
    let again = try CodexHooksMerge.merge(
        existingData: merged.data, interpreter: "/usr/bin/python3", adapterPath: adapter)
    #expect(again.wrote == false)
}

@Test func codexHooksMerge_preservesForeignPreToolUse() throws {
    let existing = """
    {
      "hooks": {
        "PreToolUse": [
          {
            "matcher": "Bash",
            "hooks": [
              { "type": "command", "command": "other-guard evaluate", "timeout": 10 }
            ]
          }
        ]
      }
    }
    """
    let adapter = "/opt/rv-home/.codex/hooks/rv-guard.py"
    let merged = try CodexHooksMerge.merge(
        existingData: Data(existing.utf8),
        interpreter: "/usr/bin/python3",
        adapterPath: adapter
    )
    #expect(merged.wrote)
    let root = try #require(JSONSerialization.jsonObject(with: merged.data) as? [String: Any])
    let hooksRoot = try #require(root["hooks"] as? [String: Any])
    let pre = try #require(hooksRoot["PreToolUse"] as? [[String: Any]])
    #expect(pre.count == 3)
    let foreign = try #require(pre[0]["hooks"] as? [[String: Any]])
    #expect(foreign[0]["command"] as? String == "other-guard evaluate")
    for group in pre.dropFirst() {
        let rv = try #require(group["hooks"] as? [[String: Any]])
        #expect(rv[0]["command"] as? String == "\(adapterLauncher)/usr/bin/python3 -I -S \(adapter)")
    }
}

@Test func codexHooksMerge_uninstallStripsFingerprintAndKeepsForeign() throws {
    let existing = """
    {
      "hooks": {
        "PreToolUse": [
          {
            "matcher": "Bash",
            "hooks": [
              { "type": "command", "command": "other-guard evaluate", "timeout": 10 }
            ]
          },
          {
            "matcher": "Bash",
            "hooks": [
              { "type": "command", "command": "python3 /tmp/.codex/hooks/rv-guard.py", "timeout": 5 }
            ]
          }
        ]
      }
    }
    """
    let next = try #require(try CodexHooksMerge.uninstall(existingData: Data(existing.utf8)))
    let root = try #require(JSONSerialization.jsonObject(with: next) as? [String: Any])
    let hooksRoot = try #require(root["hooks"] as? [String: Any])
    let pre = try #require(hooksRoot["PreToolUse"] as? [[String: Any]])
    #expect(pre.count == 1)
    let foreign = try #require(pre[0]["hooks"] as? [[String: Any]])
    #expect(foreign[0]["command"] as? String == "other-guard evaluate")
}

@Test func codexHooksMerge_uninstallEmptyReturnsNil() throws {
    let existing = """
    {
      "hooks": {
        "PreToolUse": [
          {
            "matcher": "Bash",
            "hooks": [
              { "type": "command", "command": "python3 /tmp/.codex/hooks/rv-guard.py", "timeout": 5 }
            ]
          }
        ]
      }
    }
    """
    #expect(try CodexHooksMerge.uninstall(existingData: Data(existing.utf8)) == nil)
}

@Test func codexHooksMerge_unreadableThrows() {
    #expect(throws: CodexHooksMergeError.unreadable) {
        _ = try CodexHooksMerge.merge(existingData: Data("[]".utf8), interpreter: "/usr/bin/python3", adapterPath: "/x")
    }
}
