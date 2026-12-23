import Testing
import RVDomain
@testable import RVEngine

@Test func evaluateFileTool_deniesCatalogHitWithCoreSecretsPattern() {
    let result = evaluateFileTool(
        FileToolAction(kind: .read, path: FileToolPath(rawValue: "/tmp/rv-oracle/.env"))
    )
    guard case .deny(let deny, let matched) = result.outcome else {
        Issue.record("expected deny for .env")
        return
    }
    #expect(deny.ruleID.rawValue == "core.secrets:env")
    #expect(deny.reason == "Access to a sensitive path is not allowed.")
    #expect(matched?.ruleID.rawValue == "core.secrets:env")
    #expect(matched?.patternName == "env")
    #expect(UnlockableDeny.isPinned(result))
    #expect(UnlockableDeny.matches(result: result, cwd: WorkingDirectory(validating: "/tmp")) == false)
}

@Test func evaluateFileTool_allowsOrdinaryProjectFile() {
    let result = evaluateFileTool(
        FileToolAction(kind: .read, path: FileToolPath(rawValue: "/tmp/rv-oracle/src/main.swift"))
    )
    #expect(result.decision == .allow)
    #expect(UnlockableDeny.isPinned(result) == false)
}

@Test func evaluateFileTool_emptyPathDeniesWithoutPackEvaluate() {
    let result = evaluateFileTool(
        FileToolAction(kind: .write, path: FileToolPath(rawValue: "   "))
    )
    guard case .deny(let deny, _) = result.outcome else {
        Issue.record("expected deny for empty path")
        return
    }
    #expect(deny.ruleID.pack == .coreSecrets)
    #expect(UnlockableDeny.isPinned(result))
}

@Test func evaluateFileTool_allowPathSuppressesProjectEnv() {
    let result = evaluateFileTool(
        FileToolAction(kind: .read, path: FileToolPath(rawValue: "/tmp/rv-oracle/.env")),
        secretPaths: SecretPathDecider(allowPaths: SecretAllowPathSet(literals: ["/tmp/rv-oracle/.env"]))
    )
    #expect(result.decision == .allow)
}

@Test func evaluateFileTool_allowPathDoesNotExemptHostAuth() {
    let result = evaluateFileTool(
        FileToolAction(
            kind: .read,
            path: FileToolPath(rawValue: "~/.claude/.credentials.json")
        ),
        secretPaths: SecretPathDecider(allowPaths: SecretAllowPathSet(literals: ["~/.claude/.credentials.json"]))
    )
    guard case .deny(let deny, _) = result.outcome else {
        Issue.record("expected host-auth deny")
        return
    }
    #expect(deny.ruleID.rawValue == "core.secrets:host-claude-auth")
}

@Test func evaluateFileTool_hostAuthHitsArePinned() {
    let result = evaluateFileTool(
        FileToolAction(
            kind: .read,
            path: FileToolPath(rawValue: "~/.claude/.credentials.json")
        )
    )
    guard case .deny(let deny, _) = result.outcome else {
        Issue.record("expected deny for Claude credentials")
        return
    }
    #expect(deny.ruleID.rawValue == "core.secrets:host-claude-auth")
    #expect(UnlockableDeny.isPinned(result))
}

// MARK: - Alias resolution (F-2: symlink aliases must not disarm path rules)

private func mapping(_ pairs: [String: String]) -> SecretPathResolution {
    SecretPathResolution { candidate in pairs[candidate] }
}

@Test func evaluateFileTool_symlinkResolvesToSecretPath() {
    let result = evaluateFileTool(
        FileToolAction(kind: .read, path: FileToolPath(rawValue: "$HOME/ss/k")),
        secretPaths: SecretPathDecider(resolution: mapping(["$HOME/ss/k": "~/.ssh/id_rsa"]))
    )
    guard case .deny(let deny, _) = result.outcome else {
        Issue.record("expected deny for resolved id_rsa")
        return
    }
    #expect(deny.ruleID.rawValue == "core.secrets:id-rsa")
    #expect(UnlockableDeny.isPinned(result))
}

@Test func evaluateFileTool_resolvedAliasExemptable() {
    let result = evaluateFileTool(
        FileToolAction(kind: .read, path: FileToolPath(rawValue: "$HOME/ss/k")),
        secretPaths: SecretPathDecider(
            allowPaths: SecretAllowPathSet(literals: ["~/.env"]),
            resolution: mapping(["$HOME/ss/k": "~/.env"])
        )
    )
    #expect(result.decision == .allow)
}

@Test func evaluateFileTool_typedExemptDoesNotExemptResolved() {
    let result = evaluateFileTool(
        FileToolAction(kind: .read, path: FileToolPath(rawValue: "~/b/.env")),
        secretPaths: SecretPathDecider(
            allowPaths: SecretAllowPathSet(literals: ["~/b/.env"]),
            resolution: mapping(["~/b/.env": "~/.aws/config"])
        )
    )
    guard case .deny(let deny, _) = result.outcome else {
        Issue.record("expected deny for resolved aws config")
        return
    }
    #expect(deny.ruleID.rawValue == "core.secrets:home-aws")
}

@Test func evaluateFileTool_resolvedToBenignPath_stillDeniesTypedSecret() {
    // `.env -> config/dev.env` holds the secret its name promises; the shell
    // door denies `cat ~/.env` on its typed pass, and the file door agrees.
    let result = evaluateFileTool(
        FileToolAction(kind: .read, path: FileToolPath(rawValue: "~/.env")),
        secretPaths: SecretPathDecider(resolution: mapping(["~/.env": "/tmp/ok.txt"]))
    )
    guard case .deny(let deny, _) = result.outcome else {
        Issue.record("expected deny for a symlinked .env")
        return
    }
    #expect(deny.ruleID.rawValue == "core.secrets:env")

    // An exemption on the typed spelling still clears it.
    let exempt = evaluateFileTool(
        FileToolAction(kind: .read, path: FileToolPath(rawValue: "~/.env")),
        secretPaths: SecretPathDecider(
            allowPaths: SecretAllowPathSet(literals: ["~/.env"]),
            resolution: mapping(["~/.env": "/tmp/ok.txt"]))
    )
    #expect(exempt.decision == .allow)
}

@Test func evaluateFileTool_noResolution_keepsTypedOnlyBehavior() {
    let result = evaluateFileTool(
        FileToolAction(kind: .read, path: FileToolPath(rawValue: "~/.ssh/id_rsa"))
    )
    guard case .deny(let deny, _) = result.outcome else {
        Issue.record("expected deny for id_rsa")
        return
    }
    #expect(deny.ruleID.rawValue == "core.secrets:id-rsa")
}

@Test func evaluateFileTool_allowsCageHomeCacheAndTmpUnderRvConfig() {
    for path in [
        "/Users/u/.config/rv/workspaces/proj-abcd/home/go/pkg/mod/x/y.go",
        "/Users/u/.config/rv/workspaces/proj-abcd/home/.claude/plans/p.md",
        "/Users/u/.config/rv/workspaces/proj-abcd/cache/build/x.o",
        "/Users/u/.config/rv/workspaces/proj-abcd/tmp/scratch.txt",
        "~/.config/rv/workspaces/proj-abcd/tmp/scratch.txt",
        "$HOME/.config/rv/workspaces/proj-abcd/home/a.txt",
    ] {
        for kind in [FileToolKind.read, .write] {
            let result = evaluateFileTool(FileToolAction(kind: kind, path: FileToolPath(rawValue: path)))
            #expect(result.decision == .allow, "\(path)")
        }
    }
}

@Test func evaluateFileTool_stillDeniesRvConfigOutsideCageScratch() {
    // Reads of rv's config folder run except where a key, token or login
    // may be (pack fix 1, Chris 21 Dec 2026); every write still stops.
    let readable: Set<String> = [
        "/Users/u/.config/rv/policy.toml",
        "/Users/u/.config/rv/other/proj-abcd/home/x",
        "/Users/u/.config/rv/policy.toml/workspaces/proj-abcd/home/x",
        // rv's shims in a caged workspace hold no key (Chris, 22 Dec 2026
        // 13:31Z, "Yes, keep only key files").
        "/Users/u/.config/rv/workspaces/proj-abcd/bin/git",
    ]
    for path in [
        "/Users/u/.config/rv/policy.toml",
        "~/.config/rv/policy-revisions.key",
        "/Users/u/.config/rv/workspaces",
        "/Users/u/.config/rv/workspaces/proj-abcd",
        "/Users/u/.config/rv/workspaces/proj-abcd/bin/git",
        "/Users/u/.config/rv/workspaces/proj-abcd/home/../../../policy.toml",
        "/Users/u/.config/rv/workspaces/proj-abcd/tmp/../../policy.toml",
        "/Users/u/.config/rv/other/proj-abcd/home/x",
        "/Users/u/.config/rv/policy.toml/workspaces/proj-abcd/home/x",
    ] {
        for kind in [FileToolKind.read, .edit] {
            let result = evaluateFileTool(FileToolAction(kind: kind, path: FileToolPath(rawValue: path)))
            if kind == .read, readable.contains(path) {
                #expect(result.decision == .allow, "read \(path)")
                continue
            }
            guard case .deny(let deny, _) = result.outcome else {
                Issue.record("expected deny for \(kind) \(path)")
                continue
            }
            #expect(deny.ruleID.rawValue == "core.secrets:home-rv-config", "\(path)")
        }
    }
}

/// The judge's compiled models and Core ML crash marker live here; an
/// agent that could write them could plant a model or reset the crash
/// history. Reading them runs (pack fix 1, Chris 21 Dec 2026).
@Test func evaluateFileTool_deniesJudgeModelCache() {
    for path in [
        "~/.config/rv/cache/laya/models/abc-def.mlmodelc/weights/weight.bin",
        "$HOME/.config/rv/cache/laya/models/abc-def.mlmodelc.manifest.json",
        "/Users/u/.config/rv/cache/laya/guard/coreml-in-flight",
        "/Users/u/.config/rv/cache/laya/guard/coreml-crashes.json",
    ] {
        let read = evaluateFileTool(FileToolAction(kind: .read, path: FileToolPath(rawValue: path)))
        #expect(read.decision == .allow, "read \(path)")
        for kind in [FileToolKind.edit, .write] {
            let result = evaluateFileTool(FileToolAction(kind: kind, path: FileToolPath(rawValue: path)))
            guard case .deny(let deny, _) = result.outcome else {
                Issue.record("expected deny for \(kind) \(path)")
                continue
            }
            #expect(deny.ruleID.rawValue == "core.secrets:home-rv-config", "\(path)")
        }
    }
}
