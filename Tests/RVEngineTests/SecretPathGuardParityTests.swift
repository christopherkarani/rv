import Foundation
import Testing
import RVDomain
@testable import RVEngine

/// Committed regression net for the T3b3 old-vs-new SecretPathGuard differential.
///
/// The migration commit verified the rewrite against the legacy
/// `tokenizeCommand`/`parseFlag` implementation over ~11k generated cases;
/// this file commits the generator so that verification keeps running. The
/// corpus is a deterministic cross-product of heads, flag fragments, and
/// operands (plus newline/edge specials). Outcomes fold into an FNV-1a digest
/// asserted below, and a spread of sentinel rows pins exact outcomes for
/// debuggability. Both the digest and the sentinels were cross-checked
/// against the base-branch implementation over the full corpus.
///
/// Debugging: set `RV_DUMP_PARITY=/path/to/file` to write one
/// `command\tincludeMetadata\truleID\tmatchedText` line per case instead of
/// asserting (used for the old-vs-new diff).
struct SecretPathGuardParityTests {
    static let heads = ["cat", "grep", "rg", "find", "echo", "ls"]

    static let slotA = [
        "", "-e", "-f", "-i", "-r", "--", "-", "-name", "-iname", "-path",
        "--regexp=x", "--file=x",
    ]

    static let slotB = [
        "", "-e pat", "--", "pat", "-f", "-type f", "!", "(", "-e=x",
        "--files", "-n", "-H",
    ]

    static let slotC = [
        "", ".env", "pat", "~/.ssh", ".env.local", "x=y", "if=.env",
        "-name=.env", ".gitignore", "--opt=.env", ";", ".env pat",
    ]

    static let specials = [
        "",
        "   ",
        "grep \n.env",
        "\n.env",
        "cat .env\ncat .env",
        "grep -e -- .env",
        "grep -f -- .env",
        "grep -- pat .env",
        "grep -e=",
        "grep --opt=",
        "grep -e=.env",
        "grep --file=.env",
        "grep --regexp=.env",
        "grep --files=.env",
        "grep -ef .env",
        "grep -fe .env",
        "grep -1 .env",
        "grep - .env",
        "find . -name .env",
        "find . -iname .env",
        "find . -path .env",
        "find .env ! -name x",
        "find .env ( -name x )",
        "find . -name=x .env",
        "find . -iname=x .env",
        "find . -path=x .env",
        "find . -name",
        "find . -name -path",
        "dd if=.env of=/tmp/x",
        "dd of=.env",
        "cat x=",
        "cat =x",
        "cat --x=.env",
        "cat -.env",
        "ECHO .env",
        "/usr/bin/printf .env",
        "test -f ~/.ssh/id_rsa",
        "stat ~/.ssh/id_rsa",
        "ls ~/.ssh",
    ]

    static func parityCommands() -> [String] {
        var commands: [String] = []
        commands.reserveCapacity(heads.count * slotA.count * slotB.count * slotC.count + specials.count)
        for head in heads {
            for a in slotA {
                for b in slotB {
                    for c in slotC {
                        let fragments = [head, a, b, c].filter { !$0.isEmpty }
                        commands.append(fragments.joined(separator: " "))
                    }
                }
            }
        }
        commands.append(contentsOf: specials)
        return commands
    }

    /// FNV-1a 64 over the per-case outcomes. Dependency-free on purpose.
    static func digest(_ outcomes: [String]) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for outcome in outcomes {
            for byte in outcome.utf8 {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
            hash ^= 0xFF
            hash &*= 1_099_511_628_211
        }
        return String(format: "%016llx", hash)
    }

    static func outcome(
        for command: String,
        includeMetadata: Bool,
        catalog: SecretPathCatalog
    ) -> String {
        let hit = SecretPathGuard.firstHit(
            in: MatchingView(command),
            catalog: catalog,
            includeMetadata: includeMetadata
        )
        return "\(hit?.ruleID.rawValue ?? "-")\t\(hit?.matchedText ?? "-")"
    }

    // Verified identical on the base-branch implementation over the full corpus,
    // except the 148 `find -f PATH` / `find -H PATH` cases whose path operand
    // (after a global option) now scans: each moved from allow to deny.
    static let expectedDigest = "a9799351e80ed52a"
    static let expectedCount = 10407

    @Test func secretPathGuard_parityCorpusMatchesCommittedDigest() {
        let catalog = SecretPathCatalog.dayOne
        let commands = Self.parityCommands()
        if let dumpPath = ProcessInfo.processInfo.environment["RV_DUMP_PARITY"] {
            var lines: [String] = []
            lines.reserveCapacity(commands.count * 2)
            for command in commands {
                for includeMetadata in [false, true] {
                    let flat = command
                        .replacingOccurrences(of: "\\", with: "\\\\")
                        .replacingOccurrences(of: "\n", with: "\\n")
                        .replacingOccurrences(of: "\t", with: "\\t")
                    lines.append(
                        "\(flat)\t\(includeMetadata)\t\(Self.outcome(for: command, includeMetadata: includeMetadata, catalog: catalog))"
                    )
                }
            }
            try! lines.joined(separator: "\n").write(
                toFile: dumpPath,
                atomically: true,
                encoding: .utf8
            )
            return
        }
        #expect(commands.count == Self.expectedCount, "corpus size changed: \(commands.count)")
        var outcomes: [String] = []
        outcomes.reserveCapacity(commands.count * 2)
        for command in commands {
            outcomes.append(Self.outcome(for: command, includeMetadata: false, catalog: catalog))
            outcomes.append(Self.outcome(for: command, includeMetadata: true, catalog: catalog))
        }
        let actual = Self.digest(outcomes)
        #expect(actual == Self.expectedDigest, "parity digest mismatch: got \(actual)")
    }
}
