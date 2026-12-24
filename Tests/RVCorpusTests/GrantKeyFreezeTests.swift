import RVTestLaws
import Testing
import RVDomain
import RVEngine

/// The matching view is the key of every allow-once grant, allowlist entry
/// and M-07 digest, so its bytes must not move when the tokenizer changes.
/// Since S1, `ShellPipeline.tokenize` follows the shell parse while the view
/// is still built from the frozen `grantKeyTokens` loop. This pins the view
/// and the masked segments of a fixed, seeded set of shell-like commands to
/// a digest taken on main before S1 (92b7c7dc3). A change here
/// invalidates grants users hold: never update the digest to go green.
@Suite("Grant key freeze")
struct GrantKeyFreezeTests {
    static let pinnedDigest: UInt64 = 16_995_670_971_634_206_680

    /// Seconds alone; minutes when the whole target shares a CI runner's
    /// cores (118 to 203 s seen), so the limit only ends a hang.
    @Test(.timeLimit(.minutes(20)))
    func matchingViewBytesMatchTheFrozenDigest() {
        var digest = FNV1a()
        for command in Self.commands() {
            digest.add(command)
            digest.add(Normalize.matchingView(of: command).rawValue)
            for segment in Normalize.maskedSegments(of: command) { digest.add(segment) }
        }
        #expect(digest.value == Self.pinnedDigest, "digest \(digest.value)")
    }

    /// 20,000 commands from words, quotes, escapes, expansions and operators,
    /// plus every line of the generator's own seed list. Deterministic.
    static func commands() -> [String] {
        let pieces = [
            "git", "reset", "--hard", "push", "-f", "--force", "rm", "-rf", "~", "/", "bash", "-c", "sh", "eval",
            "sudo", "env", "A=1", "echo", "cat", "~/.ssh/id_rsa", ".env", "tee", "perl", "-pi", "-e", "python3",
            "x", "a b", "'", "\"", "\\", "\\\n", "$", "$(", ")", "`", "$'", "\\x67", "${IFS}", "{a,b}", "{", "}",
            ";", "&&", "||", "|", "&", ">", ">>", "2>", "<", "<<", "EOF", "\n", " ", "\t", "#", "*", "?", "[",
            "]", "(", "=", "-", "--", "commit", "-m", "checkout", "--", ".", "find", "-delete", "xargs", "\u{00A0}",
            "é", "\r\n",
        ]
        var random = SplitMix64(seed: 0x6EA7_0001)
        var out: [String] = []
        out.reserveCapacity(20_000)
        for _ in 0..<20_000 {
            let count = Int.random(in: 1...12, using: &random)
            var text = ""
            for _ in 0..<count {
                text += pieces.randomElement(using: &random)!
                if Bool.random(using: &random) { text += " " }
            }
            out.append(text)
        }
        return out
    }
}

/// 64-bit FNV-1a over UTF-8, with a separator byte after each string.
private struct FNV1a {
    var value: UInt64 = 0xCBF2_9CE4_8422_2325

    mutating func add(_ text: String) {
        for byte in text.utf8 { mix(byte) }
        mix(0xFF)
    }

    private mutating func mix(_ byte: UInt8) {
        value ^= UInt64(byte)
        value &*= 0x0000_0100_0000_01B3
    }
}
