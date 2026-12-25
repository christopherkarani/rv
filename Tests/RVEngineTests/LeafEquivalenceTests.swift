import Foundation
import RVTestLaws
import Testing
@testable import RVDomain
@testable import RVEngine

/// Each engine text function that was rewritten to be cheap answers as the
/// old one did (`LeafReference`), on the corpus commands and on seeded
/// mixes of them with quotes, heredocs, blanks and Unicode.
@Suite("Cheap leaf functions answer as before")
struct LeafEquivalenceTests {
    static let corpus: [String] = {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/corpus")
        func strings(_ value: JSONValue) -> [String] {
            switch value {
            case .object(let members): members.values.flatMap(strings)
            case .array(let items): items.flatMap(strings)
            case .string(let text): [text]
            case .number, .bool, .null: []
            }
        }
        var found: Set<String> = []
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)),
                let value = try? JSONDecoder().decode(JSONValue.self, from: data)
            else { continue }
            found.formUnion(strings(value))
        }
        return found.sorted()
    }()

    static let atoms = [
        "'", "\"", "`", "$(", ")", "(", "{", "}", "{a,b}", "${", ",", "\\", "\n", "\n\n", "\r\n", "\r", "\t", " ", "  ",
        "\u{B}", "\u{C}", "\u{0}", "\u{85}", "\u{A0}", "\u{2003}", "\u{2028}", "\u{200B}", "\u{301}", "\u{200D}", "\u{FEFF}",
        "é", "e\u{301}", "👩‍👩‍👧", "🇰🇪", "<<'EOF'\n", "<<EOF\n", "<<-EOF\n", "<<'é'\n", "\nEOF\n", "\nEOF\r\n", "\n\tEOF\n", "\nEOF",
        "EOF\u{301}", "\ne\u{301}\n", "|", "||", "&&", ";", "&", "2>&1", "2>/dev/null", ">", "<",
        "ls ", "stat ", "time ls ", "cat ", "head ", "jq ", " -L x", "~/.config/rv/launchd.log", "~/.config/rv/mcp.json",
        "~/.config/rv/decisions/a.jsonl", " | head", " | xargs cat", "; }", "done | cat", "rv run -- ", "npm test", "rv run ls; ",
        "PATH", "PATH=/x", "=", "alias", "enable ", "source", "hash -p", ". ", "()", "A=/tmp/x", "$A", "${A}", "$A\u{301}", "A", "AB", "$AB",
        "Bearer abc", "-", "_", "ghp_", "sk-", "AKIA", "eyJ", "github_pat_", "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6", ".", "Z9Z9Z9Z9Z9Z9Z9Z9",
    ]

    /// The corpus as written, then `count` mixes: atoms joined, or a corpus
    /// command with atoms written into it.
    static func inputs(seed: UInt64, count: Int = 3_000) -> [String] {
        var random = SplitMix64(seed: seed)
        return corpus + (0..<count).map { round in
            if round % 2 == 0 {
                return (0...random.below(14)).map { _ in atoms[random.below(atoms.count)] }.joined()
            }
            var characters = Array(corpus[random.below(corpus.count)].prefix(400))
            for _ in 0...random.below(3) {
                characters.insert(contentsOf: atoms[random.below(atoms.count)], at: random.below(characters.count + 1))
            }
            return String(characters)
        }
    }

    /// Same bytes, not only equal Strings: `==` takes `é` and `e\u{301}` as one.
    static func same(_ new: String?, _ old: String?) -> Bool {
        new.map { Array($0.utf8) } == old.map { Array($0.utf8) }
    }

    @Test func corpusIsRead() {
        #expect(Self.corpus.count > 1_000)
    }

    @Test func trimmingMatchesFoundation() {
        let ends = (0...127).map { String(UnicodeScalar(UInt8($0))) } + Self.atoms
        var texts = Self.inputs(seed: 1) + [""]
        for end in ends {
            texts += [end, end + end, end + "a b" + end, " \t" + end, end + "\n ", " \(end)a", "a\(end) ", "\r\n" + end, end + "\r\n"]
        }
        for text in texts {
            for set in [BlankSet.whitespaces, .whitespacesAndNewlines] {
                let old = text.trimmingCharacters(in: set.characters)
                #expect(Self.same(text.trimmingCharacters(in: set), old), "\(text.debugDescription)")
                #expect(Self.same(text.dropFirst().trimmingCharacters(in: set), text.dropFirst().trimmingCharacters(in: set.characters)))
            }
        }
    }

    @Test func heredocBodiesMatch() {
        var placed = 0
        for text in Self.inputs(seed: 2) {
            let delimiters = ["EOF", "é", "e\u{301}", "\r", "EOF\r", "'"]
            // Every line start, as a header's end would give it.
            let starts = [text.startIndex] + text.indices.filter { text[$0] == "\n" }.prefix(4).map { text.index(after: $0) }
            for delimiter in delimiters {
                for stripTabs in [false, true] {
                    #expect(
                        Self.same(
                            heredocBody(text, delimiter: delimiter, stripTabs: stripTabs),
                            LeafReference.heredocBody(text, delimiter: delimiter, stripTabs: stripTabs)),
                        "\(text.debugDescription) \(delimiter.debugDescription)")
                    for start in starts {
                        let new = placeBody(in: text, from: start, delimiter: delimiter, stripTabs: stripTabs)
                        let old = LeafReference.placeBody(in: text, from: start, delimiter: delimiter, stripTabs: stripTabs)
                        if new != nil { placed += 1 }
                        #expect(new == old, "\(text.debugDescription) \(delimiter.debugDescription)")
                    }
                }
            }
        }
        #expect(placed > 100)
    }

    @Test func braceExpansionMatches() {
        var random = SplitMix64(seed: 3)
        let parts = ["{", "}", ",", "$", "{", "}", ",", "a", "é", "\u{301}", "{a,b}", "{c,{d,e}}", "\\", "..", "{x}"]
        let words = (0..<6_000).map { _ in (0...random.below(16)).map { _ in parts[random.below(parts.count)] }.joined() }
        var expanded = 0
        for word in words + Self.inputs(seed: 4) {
            let new = braceExpanded(word)
            let old = LeafReference.braceExpanded(word)
            if new.map({ $0.count > 1 }) ?? true { expanded += 1 }
            #expect(new?.map { Array($0.utf8) } == old?.map { Array($0.utf8) }, "\(word.debugDescription)")
        }
        #expect(expanded > 1_000)
        // Both bounds: too many words, and too many rounds.
        for word in [String(repeating: "{a,b}", count: 6), String(repeating: "{a,b}", count: 7), "{" + String(repeating: "a,", count: 64) + "}"] {
            #expect(braceExpanded(word) == LeafReference.braceExpanded(word))
        }
    }

    @Test func assignmentScansMatch() {
        for text in Self.inputs(seed: 5) {
            for name in ["A", "AB", "PATH", "é"] {
                for assignments in 0...2 {
                    #expect(
                        nameAppearsOnlyAsUses(name, in: Array(text), assignments: assignments)
                            == LeafReference.nameAppearsOnlyAsUses(name, in: text, assignments: assignments),
                        "\(text.debugDescription)")
                }
                for asWords in [false, true] {
                    let new = substitute(name, with: "/tmp/v w", in: text, asWords: asWords)
                    #expect(
                        Self.same(new, LeafReference.substitute(name, with: "/tmp/v w", in: text, asWords: asWords)),
                        "\(text.debugDescription)")
                    // A piece with no `$` is not looked at (`resolvingVisibleAssignments`).
                    if text.contains("$" as Character) == false { #expect(Self.same(new, text), "\(text.debugDescription)") }
                }
            }
            for needles in [["<<"], ["<<", "((", "$'"]] {
                #expect(containsUnquoted(text, needles) == LeafReference.containsUnquoted(text, needles), "\(text.debugDescription)")
            }
        }
    }

    @Test func listingAndLogBlankingMatch() {
        var random = SplitMix64(seed: 11)
        let heads = ["cat ", "tail -2 ", "jq . ", "jq -L x ", "ls ", "stat ", "time ls ", "'cat' ", "wc -l ", "rm ", "echo é "]
        let paths = [
            "~/.config/rv/launchd.log", "/home/a/.config/rv/blocks.jsonl", "~/.config/rv/decisions/*.jsonl", "~/.config/rv/mcp.json",
            "~/.config/rv/../x", "~/.config/rv", "src/é.txt", "~/.ssh/id_rsa", "",
        ]
        let ends = ["; ", "\n", " && ", " | head -1; ", " | xargs cat; ", " 2>&1\n", " 2>/dev/null; ", " > out; ", "; }; ", " | cat; done | sh\n", "\r\n"]
        let reads = (0..<4_000).map { _ in
            (0...random.below(5)).map { _ in
                heads[random.below(heads.count)] + paths[random.below(paths.count)] + ends[random.below(ends.count)]
            }.joined()
        }
        var blanked = 0
        var listed = 0
        for text in reads + Self.inputs(seed: 6) {
            let segments = splitSegments(text)
            for includeMetadata in [false, true] {
                let new = SecretPathGuard.blankingMetadataSegments(segments, in: text, includeMetadata: includeMetadata)
                if new != text { listed += 1 }
                #expect(
                    Self.same(
                        new,
                        LeafReference.blankingMetadataSegments(segments, in: text, includeMetadata: includeMetadata)),
                    "\(text.debugDescription)")
            }
            for atTop in [.none, SecretPathGuard.TopLevelSegments(view: text, pieces: splitTopLevel(text))] {
                let new = SecretPathGuard.blankingReadableRVLogs(segments, in: text, atTop: atTop)
                if new != text { blanked += 1 }
                #expect(Self.same(new, LeafReference.blankingReadableRVLogs(segments, in: text, atTop: atTop)), "\(text.debugDescription)")
            }
        }
        #expect(blanked > 500)
        #expect(listed > 500)
    }

    @Test func rvRunLinesMatch() {
        var random = SplitMix64(seed: 7)
        let parts = [
            "rv run -- npm test", "rv run -- git push", "npm run x", "PATH", "PATH=/x", "=y", "alias", "enable", "g()", "g(", ")",
            "echo '", "'", "cat <<E", "hash -r", ". x", "rv (", "rv run -- rv run -- ls", "\u{301}", "rv run é",
        ]
        let gaps = ["; ", "\n", " && ", "\r\n", " | ", "\r", " "]
        let lines = (0..<6_000).map { _ in
            (0...random.below(9)).map { _ in parts[random.below(parts.count)] + gaps[random.below(gaps.count)] }.joined()
        }
        var dropped = 0
        for line in lines + Self.inputs(seed: 8) {
            let new = ShellPipeline.droppingRVRun(line)
            if new != nil { dropped += 1 }
            #expect(Self.same(new, LeafReference.droppingRVRun(line)), "\(line.debugDescription)")
        }
        #expect(dropped > 1_000)
    }

    @Test func tokenPrefixRedactionMatches() {
        var random = SplitMix64(seed: 9)
        let tails = ["", "a1B2", "Z9Z9Z9Z9Z9Z9Z9Z9", "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8s9T0a1B2c3D4e5F6g7H8", ".", "-", "_", "é", "\u{301}", "\u{0}"]
        let prefixes = CommandLineRedaction.tokenPrefixes.map(\.prefix)
        let keys = (0..<6_000).map { _ in
            (0...random.below(3)).map { _ in
                [" ", "'", "=", "a", "-", "/", "", "é"][random.below(8)] + prefixes[random.below(prefixes.count)]
                    + (0...random.below(3)).map { _ in tails[random.below(tails.count)] }.joined()
            }.joined()
        }
        var hidden = 0
        for text in keys + Self.inputs(seed: 10) {
            let new = CommandLineRedaction.tokenPrefixesRedacted(text)
            if new != text { hidden += 1 }
            #expect(Self.same(new, LeafReference.tokenPrefixesRedacted(text)), "\(text.debugDescription)")
        }
        #expect(hidden > 1_000)
    }

    /// The scans' own patterns compile once: the same regex object answers
    /// every call, and a broken one still counts as a match.
    @Test func fixedPatternsCompileOnce() throws {
        let pattern = #"\bleaf_equivalence_probe\s*\("#
        #expect(try EngineRegex.fixed(pattern).regex() === EngineRegex.fixed(pattern).regex())
        #expect(matches("leaf_equivalence_probe (1)", pattern: pattern))
        #expect(matches("leaf_equivalence_probe", pattern: pattern) == false)
        #expect(matches("x", pattern: "(leaf_unclosed"))
        #expect(matches("x", pattern: "(leaf_unclosed"))
    }
}
