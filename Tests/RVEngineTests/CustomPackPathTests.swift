import Testing
import RVDomain
@testable import RVEngine

/// G5: the custom packs folder is rv's own config. An agent's file tool
/// cannot write or read it, and `rv packs new` is the owner's.
@Test func evaluateFileTool_deniesThePacksFolder() {
    for path in [
        "~/.config/rv/packs/evil.json",
        "/Users/u/.config/rv/packs/acme.json",
        "$HOME/.config/rv/packs/acme.json",
        "/Users/u/.config/rv/packs",
    ] {
        for kind in [FileToolKind.read, .write] {
            let result = evaluateFileTool(FileToolAction(kind: kind, path: FileToolPath(rawValue: path)))
            #expect(result.decision != .allow, "\(kind) \(path)")
        }
    }
}

@Test func selfProtection_packsNewIsTheOwners_testAndListAreNot() {
    for raw in ["rv packs new acme", "rv packs new", "rv packs --json new acme"] {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: raw)), "\(raw)")
    }
    for raw in ["rv packs", "rv packs test custom.acme", "rv packs test ./acme.json", "rv protect custom.acme"] {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: raw)) == false, "\(raw)")
    }
}
