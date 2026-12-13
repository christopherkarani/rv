import Foundation
import Testing
@testable import RVEngine

// QuickReject's byte scans moved from `UnsafeBufferPointer` to `Swift.Span`.
// These pin the move: the reference below restates the pre-Span algorithm
// over `[UInt8]`, and every input must get the same answer from both.

private func referenceEmptyParenPair(_ text: String) -> Bool {
    let bytes = Array(text.utf8)
    var index = 0
    while index < bytes.count {
        if bytes[index] == UInt8(ascii: "(") {
            var cursor = index + 1
            while cursor < bytes.count, [9, 10, 13, 32].contains(bytes[cursor]) {
                cursor += 1
            }
            if cursor < bytes.count, bytes[cursor] == UInt8(ascii: ")") {
                return true
            }
        }
        index += 1
    }
    return false
}

private func referenceKeywordHits(_ keyword: String, in text: String) -> Bool {
    guard keyword.unicodeScalars.allSatisfy({ $0.isASCII && (97...122).contains($0.value) }) else {
        return text.contains(keyword)
    }
    let haystack = Array(text.utf8)
    let needle = Array(keyword.utf8)
    guard needle.isEmpty == false, haystack.count >= needle.count else { return false }
    func lower(_ byte: UInt8) -> UInt8 { (65...90).contains(byte) ? byte + 32 : byte }
    func word(_ byte: UInt8?) -> Bool {
        guard let byte else { return false }
        return (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
            || byte == 95 || byte == 45
    }
    for start in 0...(haystack.count - needle.count) {
        let equal = (0..<needle.count).allSatisfy { lower(haystack[start + $0]) == lower(needle[$0]) }
        if equal {
            let before: UInt8? = start == 0 ? nil : haystack[start - 1]
            let after: UInt8? = start + needle.count == haystack.count ? nil : haystack[start + needle.count]
            if !word(before), !word(after) { return true }
        }
    }
    return false
}

private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Pieces that sit on every branch of the scans: word bytes on both sides of
/// a keyword, case folding, whitespace inside parens, multi-byte UTF-8, and a
/// long run so the string is heap-stored rather than small-string inline.
private let fragments = [
    "git", "GIT", "Git", "rm", "kubectl", "-", "_", ".", "/", " ", "\t", "\n", "\r",
    "(", ")", "( )", "(\t\n)", "$(", "`", ";", "&&", "é", "ü", "日本", "🙂", "\u{0301}",
    "0", "9", "Z", "a", "\"", "'", String(repeating: "x", count: 40),
]
private let keywords = [
    "git", "rm", "kubectl", "a", "z", "docker", "> /", ">/", "Git", "rm-", "日本", "é", "",
]

private func randomText(_ rng: inout SplitMix) -> String {
    let count = Int.random(in: 0...12, using: &rng)
    return (0..<count).map { _ in fragments.randomElement(using: &rng)! }.joined()
}

@Test func quickRejectSpan_emptyParenMatchesReference() {
    var rng = SplitMix(state: 0x5_9A11)
    let fixed = ["", "(", ")", "()", "( )", "(\t\r\n )", "(x)", "a ( ) b", "((", ")(", "( \u{00A0})"]
    for text in fixed + (0..<4_000).map({ _ in randomText(&rng) }) {
        #expect(
            QuickReject.containsEmptyParenPair(text) == referenceEmptyParenPair(text),
            "containsEmptyParenPair diverged on \(text.debugDescription)"
        )
    }
}

@Test func quickRejectSpan_keywordHitsMatchesReference() {
    var rng = SplitMix(state: 0xC0_FFEE)
    let fixed = ["", "git", "GIT status", ".gitignore", "digit", "git-lfs", "a git", "x_git", "git_",
                 "$(git reset --hard)", "日本git", "gité", "\u{0301}git"]
    for text in fixed + (0..<4_000).map({ _ in randomText(&rng) }) {
        for keyword in keywords {
            #expect(
                QuickReject.keywordHits(keyword, in: text) == referenceKeywordHits(keyword, in: text),
                "keywordHits(\(keyword.debugDescription)) diverged on \(text.debugDescription)"
            )
        }
    }
}

@Test func sameBytesSpan_identityAndEquality() {
    let long = String(repeating: "cat secret | ", count: 8)
    let alias = long
    let rebuilt = String(decoding: Array(long.utf8), as: UTF8.self)
    #expect(sameBytes(long, alias))
    #expect(sameBytes(long, rebuilt))
    #expect(sameBytes("ab", "ab"))
    #expect(sameBytes("", ""))
    #expect(sameBytes(long, long + " ") == false)
    // Canonically equal, different bytes: `==` says equal, sameBytes must not.
    #expect("\u{00E9}" == "e\u{0301}")
    #expect(sameBytes("\u{00E9}", "e\u{0301}") == false)
}

/// The macOS 15 path never runs on Linux or macOS 26 through QuickReject
/// (`#available` picks the storage view), so check its bytes directly.
@Test func quickRejectSpan_beforeMacOS26PathSeesTheSameBytes() {
    var rng = SplitMix(state: 0x15)
    for text in ["", "a", "日本🙂"] + (0..<500).map({ _ in randomText(&rng) }) {
        let seen = utf8SpanBeforeMacOS26(text) { span in (0..<span.count).map { span[$0] } }
        #expect(seen == Array(text.utf8), "fallback bytes diverged on \(text.debugDescription)")
    }
}

/// A long non-ASCII NSString bridges lazily on Darwin, so `utf8.span` has to
/// transcode; the answers must still match the reference.
@Test func quickRejectSpan_bridgedNonASCIIString() {
    let source = String(repeating: "é日本 ", count: 40) + "( ) git status"
    let bridged = NSString(string: source) as String
    #expect(QuickReject.containsEmptyParenPair(bridged) == referenceEmptyParenPair(source))
    #expect(QuickReject.keywordHits("git", in: bridged) == referenceKeywordHits("git", in: source))
    #expect(QuickReject.keywordHits("git", in: bridged))
}
