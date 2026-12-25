import Foundation
import RVDomain
import Testing
@testable import RVCLI
import RVPresentation

private let antigravityRvPath = "/usr/local/bin/rv"
private let antigravityAdapter = "/tmp/home/.gemini/config/hooks/rv-guard.py"

private func antigravityMerged(_ existing: String? = nil, force: Bool = false) throws -> Data {
    let data = existing.map { Data($0.utf8) }
    return try AntigravityHooksMerge.merge(
        existingData: data,
        rvPath: antigravityRvPath,
        interpreter: "/usr/bin/python3",
        adapterPath: antigravityAdapter,
        force: force
    ).data
}

@Test func antigravityMerge_isIdempotent() throws {
    let first = try antigravityMerged()
    let second = try AntigravityHooksMerge.merge(
        existingData: first,
        rvPath: antigravityRvPath,
        interpreter: "/usr/bin/python3",
        adapterPath: antigravityAdapter,
        force: false
    )
    #expect(second.wrote == false)
    #expect(second.data == first)
}

@Test func antigravityMerge_uninstallEmptyReturnsNil() throws {
    let existing = """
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
    #expect(try AntigravityHooksMerge.uninstall(existingData: Data(existing.utf8)) == nil)
}

@Test func antigravityMerge_unreadableThrows() {
    #expect(throws: AntigravityHooksMergeError.unreadable) {
        _ = try AntigravityHooksMerge.merge(
            existingData: Data("[]".utf8),
            rvPath: "/r",
            interpreter: "/usr/bin/python3",
            adapterPath: "/c/hooks/rv-guard.py",
            force: false
        )
    }
    #expect(throws: AntigravityHooksMergeError.unreadable) {
        _ = try AntigravityHooksMerge.uninstall(existingData: Data("[]".utf8))
    }
}

@Test func antigravityMerge_forceRewritesOccupied() throws {
    let occupied = Data(
        """
        {"rv-guard":{"enabled":true,"PreToolUse":[{"matcher":"run_command","hooks":[{"type":"command","command":"python3 /opt/other/rv-guard.py","timeout":10}]}]}}
        """.utf8
    )
    #expect(AntigravityHooksMerge.inspectionState(of: occupied) == .occupied)
    let merged = try AntigravityHooksMerge.merge(
        existingData: occupied,
        rvPath: antigravityRvPath,
        interpreter: "/usr/bin/python3",
        adapterPath: antigravityAdapter,
        force: true
    )
    #expect(merged.wrote)
    #expect(
        AntigravityHooksMerge.inspectionState(of: merged.data)
            == .wired(bakedPath: antigravityRvPath)
    )
}

@Test func antigravityMerge_occupiedWithoutForceThrows() {
    let occupied = Data(
        """
        {"rv-guard":{"enabled":true,"PreToolUse":[{"matcher":"run_command","hooks":[{"type":"command","command":"python3 /opt/other/rv-guard.py","timeout":10}]}]}}
        """.utf8
    )
    #expect(AntigravityHooksMerge.inspectionState(of: occupied) == .occupied)
    #expect(throws: AntigravityHooksMergeError.occupiedWithoutForce) {
        _ = try AntigravityHooksMerge.merge(
            existingData: occupied,
            rvPath: antigravityRvPath,
            interpreter: "/usr/bin/python3",
            adapterPath: antigravityAdapter,
            force: false
        )
    }
}

@Test func antigravityMerge_outdatedRewritesWithoutForce() throws {
    let shellOnly = Data(
        """
        {"rv-guard":{"enabled":true,"PreToolUse":[{"matcher":"run_command","hooks":[{"type":"command","command":"RV_BINARY=/r python3 /c/hooks/rv-guard.py","timeout":10}]}]}}
        """.utf8
    )
    #expect(AntigravityHooksMerge.inspectionState(of: shellOnly) == .outdated)
    let merged = try AntigravityHooksMerge.merge(
        existingData: shellOnly,
        rvPath: "/r",
        interpreter: "/usr/bin/python3",
        adapterPath: "/c/hooks/rv-guard.py",
        force: false
    )
    #expect(merged.wrote)
    #expect(AntigravityHooksMerge.inspectionState(of: merged.data) == .wired(bakedPath: "/r"))
}

@Test func antigravityWiring_applyReportsWiredFileTools() throws {
    let applied = try HostWiring.applyAntigravity(
        existing: nil,
        rvPath: antigravityRvPath,
        interpreter: "/usr/bin/python3",
        adapterPath: antigravityAdapter
    )
    #expect(applied.wrote)
    #expect(applied.fileTools == .wired)
    #expect(
        HostWiring.fileTools(host: .antigravity, adapterBytes: applied.data, companionJSON: nil)
            == .wired
    )
}

@Test func antigravityWiring_shellOnlyWithoutFileMatchers() {
    let shellOnly = Data(
        """
        {"rv-guard":{"enabled":true,"PreToolUse":[{"matcher":"run_command","hooks":[{"type":"command","command":"RV_BINARY=/r python3 /c/hooks/rv-guard.py","timeout":10}]}]}}
        """.utf8
    )
    #expect(
        HostWiring.fileTools(host: .antigravity, adapterBytes: shellOnly, companionJSON: nil)
            == .shellOnly
    )
    #expect(
        HostWiring.fileTools(host: .antigravity, adapterBytes: nil, companionJSON: nil)
            == .notApplicable
    )
}
