import Foundation
import Testing
@testable import RVCLI

@Test func cursorHooksMerge_preservesForeignBeforeShell() throws {
    let existing = """
    {
      "version": 1,
      "hooks": {
        "beforeShellExecution": [
          { "command": "other-guard evaluate", "timeout": 10 }
        ]
      }
    }
    """
    let adapter = "/opt/rv-home/.cursor/hooks/rv-guard.py"
    let merged = try CursorHooksMerge.merge(
        existingData: Data(existing.utf8),
        interpreter: "/usr/bin/python3",
        adapterPath: adapter
    )
    #expect(merged.wrote)
    let root = try #require(JSONSerialization.jsonObject(with: merged.data) as? [String: Any])
    let hooksRoot = try #require(root["hooks"] as? [String: Any])
    let before = try #require(hooksRoot["beforeShellExecution"] as? [[String: Any]])
    #expect(before.count == 2)
    #expect(before[0]["command"] as? String == "other-guard evaluate")
    #expect(before[1]["command"] as? String == "\(adapterLauncher)/usr/bin/python3 -I -S \(adapter)")
    #expect(before[1]["failClosed"] as? Bool == true)
}

@Test func cursorHooksMerge_uninstallEmptyReturnsNil() throws {
    let existing = """
    {
      "version": 1,
      "hooks": {
        "beforeShellExecution": [
          { "command": "python3 /tmp/.cursor/hooks/rv-guard.py", "failClosed": true, "timeout": 5 }
        ]
      }
    }
    """
    #expect(try CursorHooksMerge.uninstall(existingData: Data(existing.utf8)) == nil)
}

@Test func cursorHooksMerge_migratesOldInstallToBeforeReadFileIdempotently() throws {
    let adapter = "/tmp/home/.cursor/hooks/rv-guard.py"
    let old = """
    {
      "version": 1,
      "hooks": {
        "beforeShellExecution": [
          { "command": "python3 \(adapter)", "failClosed": true, "timeout": 5 }
        ],
        "preToolUse": [
          { "command": "python3 \(adapter)", "failClosed": true, "timeout": 5 }
        ]
      }
    }
    """
    let first = try CursorHooksMerge.merge(existingData: Data(old.utf8), interpreter: "/usr/bin/python3", adapterPath: adapter)
    #expect(first.wrote)
    let root = try #require(JSONSerialization.jsonObject(with: first.data) as? [String: Any])
    let hooksRoot = try #require(root["hooks"] as? [String: Any])
    #expect((hooksRoot["beforeReadFile"] as? [[String: Any]])?.count == 1)
    #expect((hooksRoot["beforeShellExecution"] as? [[String: Any]])?.count == 1)
    #expect((hooksRoot["preToolUse"] as? [[String: Any]])?.count == 1)
    let second = try CursorHooksMerge.merge(existingData: first.data, interpreter: "/usr/bin/python3", adapterPath: adapter)
    #expect(second.wrote == false)
    #expect(second.data == first.data)
}
