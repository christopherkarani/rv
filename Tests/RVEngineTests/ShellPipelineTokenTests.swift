import RVTestLaws
import Testing
@testable import RVEngine
import Foundation

// MARK: - Parity with the legacy byte-loop tokenizer

/// `grantKeyTokens` is the frozen byte loop the matching view (the grant
/// key) is built from: it must keep matching the pre-facade loop exactly.
@Suite struct ShellPipelineTokenParityTests {
    @Test(arguments: parityCorpus)
    func grantKeyTokens_matchLegacyByteLoop(input: String) {
        expectParity(input)
    }

    @Test(arguments: tokenizers)
    func tokenize_specExample(tokenize: Tokenizer) throws {
        let tokens = tokenize.run(#"rm -- "a b" 'c"d' --force"#)
        #expect(tokens.map(\.lexeme) == ["rm", "--", "a b", #"c"d"#, "--force"])
        #expect(tokens.map(\.wasQuoted) == [false, false, true, true, false])
        #expect(tokens.allSatisfy { $0.wasAnsiC == false })

        let argv = try #require(Argv(tokens: tokens))
        #expect(argv.program == "rm")
        #expect(argv.args == ["--", "a b", #"c"d"#, "--force"])
    }

    /// Direct goldens for behaviors the parity corpus only covers indirectly.
    @Test(arguments: tokenizers)
    func tokenize_keyBehaviors(tokenize: Tokenizer) {
        // ANSI-C keeps the `$` marker in the lexeme; decoding happens downstream.
        let ansi = tokenize.run("rm $'-rf' /")
        #expect(ansi.map(\.lexeme) == ["rm", "$-rf", "/"])
        #expect(ansi.map(\.wasQuoted) == [false, true, false])
        #expect(ansi.map(\.wasAnsiC) == [false, true, false])
        // Newline runs collapse to one structural token.
        #expect(tokenize.run("echo a\n\n\nb").map(\.lexeme) == ["echo", "a", "\n", "b"])
        // Empty quotes still emit a token.
        let empty = tokenize.run(#""""#)
        #expect(empty.count == 1)
        #expect(empty.first?.lexeme == "")
        #expect(empty.first?.wasQuoted == true)
        // Quotes concatenate with adjacent runs.
        let concat = tokenize.run(#"one""two"#)
        #expect(concat.map(\.lexeme) == ["onetwo"])
        #expect(concat.map(\.wasQuoted) == [true])
    }
}

/// Both tokenizers, for the behaviors they share.
struct Tokenizer: Sendable, CustomTestStringConvertible {
    var name: String
    var run: @Sendable (String) -> [ShellPipeline.Token]
    var testDescription: String { name }
}

let tokenizers = [
    Tokenizer(name: "grantKeyTokens") { ShellPipeline.grantKeyTokens($0) },
    Tokenizer(name: "tokenize") { ShellPipeline.tokenize($0) },
]

private func parityHolds(_ input: String) -> Bool {
    let legacy = legacyTokenizeCommand(input)
    let tokens = ShellPipeline.grantKeyTokens(input)
    return tokens.map(\.lexeme) == legacy.map(\.decoded)
        && tokens.map(\.wasQuoted) == legacy.map(\.wasQuoted)
        && tokens.map(\.wasAnsiC) == legacy.map(\.wasAnsiC)
}

private func expectParity(
    _ input: String,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    let legacy = legacyTokenizeCommand(input)
    let tokens = ShellPipeline.grantKeyTokens(input)
    let context: Comment = "input: \(input.debugDescription)"
    #expect(tokens.map(\.lexeme) == legacy.map(\.decoded), context, sourceLocation: sourceLocation)
    #expect(tokens.map(\.wasQuoted) == legacy.map(\.wasQuoted), context, sourceLocation: sourceLocation)
    #expect(tokens.map(\.wasAnsiC) == legacy.map(\.wasAnsiC), context, sourceLocation: sourceLocation)
}

private let parityCorpus: [String] = [
    "",
    " ",
    "   \t  ",
    "git",
    "  sudo git reset --hard  ",
    #""git" reset --'hard' "$(git reset --hard)" `git status`"#,
    #"git commit -m "" "git push --force""#,
    "rm -r'f' /",
    "rm -'r'f /",
    "rm $'-rf' /",
    #"rm $'\x2d\x72\x66' /"#,
    #"rm $'-\x72\x66' /"#,
    #"$'\x72m -rf /'"#,
    "bash -c $'git reset --hard'",
    "echo $'git reset --hard'",
    "echo a\ngit status",
    "echo a\r\ngit status",
    "echo a\rb\ngit status",
    "echo a\n\n\n\ngit status",
    "\n",
    "\n\n",
    "echo 'a\nb'",
    #"echo "a\nb""#,
    "echo \"\n\"",
    "echo \"abc",
    "echo 'abc",
    "echo $(git status",
    "echo $((1 + (2)))",
    "echo $()",
    "echo $(",
    "echo `abc",
    "echo `a`b`c`",
    "echo $'abc",
    "echo $'",
    "echo $",
    "echo $x",
    "echo $$",
    "echo ${TMPDIR}/build",
    #"a"b"c'd'e"#,
    "$'a'$'b'",
    "'a'$'b'\"c\"",
    "echo héllo 世界",
    "echo\u{00A0}nbsp\u{2003}em",
    "printf\tx\u{0B}y\u{0C}",
    "$'a\\nb\\t\\x41\\101\\e\\E\\r\\v\\f\\b\\a\\?\\\"\\'\\\\'",
    "echo \"$('(')\"",
    "echo '$(x)'",
    "a\"b c\"d e'f g'h",
    "one\"\"two",
    "\"\"",
    "''",
    "\"\" \"\"",
    "a;b|c&d<e>f(g)",
    "echo ok; git reset --hard",
    "cat <<'EOF' | bash\ngit reset --hard\nEOF",
    "python3 -c \"print('git reset --hard')\"",
    #"node --eval=require('child_process').execSync('git reset --hard')"#,
    "find . -name '*rm -rf*'",
    "git log --grep='git reset --hard'",
    ">/etc/passwd",
    "1>/etc/passwd",
    "&>/etc/passwd",
    "\\git reset --hard",
    "/usr/bin/git reset --hard",
    "a\u{0301}b",
]

// MARK: - Vocabulary

@Suite struct ShellPipelineVocabularyTests {
    @Test func token_defaultsAndNewline() {
        #expect(ShellPipeline.Token(lexeme: "git", wasQuoted: false).wasAnsiC == false)
        #expect(ShellPipeline.Token(lexeme: "\n", wasQuoted: false).isNewline)
        #expect(ShellPipeline.Token(lexeme: "\n", wasQuoted: true).isNewline == false)
        #expect(ShellPipeline.Token(lexeme: "\n", wasQuoted: false, wasAnsiC: true).isNewline == false)
        #expect(ShellPipeline.Token(lexeme: "a\nb", wasQuoted: true).isNewline == false)
        #expect(ShellPipeline.Token(lexeme: "git", wasQuoted: false).description == "git")
        #expect(ShellPipeline.Token(lexeme: "x", wasQuoted: false, wasAnsiC: true).wasQuoted)
    }

    @Test func token_marksInlineCode() {
        #expect(ShellPipeline.Token(lexeme: "$(git status)", wasQuoted: false).containsInlineCode)
        #expect(ShellPipeline.Token(lexeme: "`git status`", wasQuoted: false).containsInlineCode)
        #expect(ShellPipeline.Token(lexeme: "git status", wasQuoted: false).containsInlineCode == false)
        #expect(ShellPipeline.Token(lexeme: "$", wasQuoted: false).containsInlineCode == false)
        #expect(ShellPipeline.Token(lexeme: "${x}", wasQuoted: false).containsInlineCode == false)
    }

    @Test func argv_defaultsAndFullCommand() {
        let argv = Argv(program: "rm")
        #expect(argv.args == [])
        #expect(argv.fullCommand == ["rm"])
        #expect(Argv(program: "rm", args: ["-rf", "/"]).fullCommand == ["rm", "-rf", "/"])
    }

    @Test func argv_fromTokens() throws {
        #expect(Argv(tokens: []) == nil)
        #expect(Argv(tokens: [ShellPipeline.Token(lexeme: "\n", wasQuoted: false)]) == nil)
        // Leading newline: no words precede the first separator.
        #expect(
            Argv(tokens: [
                ShellPipeline.Token(lexeme: "\n", wasQuoted: false),
                ShellPipeline.Token(lexeme: "git", wasQuoted: false),
            ]) == nil
        )
        let argv = try #require(
            Argv(tokens: [
                ShellPipeline.Token(lexeme: "git", wasQuoted: false),
                ShellPipeline.Token(lexeme: "status", wasQuoted: true),
                // Quoted newline is data, not a separator: it must survive.
                ShellPipeline.Token(lexeme: "\n", wasQuoted: true),
            ])
        )
        #expect(argv.program == "git")
        #expect(argv.args == ["status", "\n"])
        // Stops at the first structural newline: multi-segment input never
        // merges into one command.
        let truncated = try #require(
            Argv(tokens: [
                ShellPipeline.Token(lexeme: "echo", wasQuoted: false),
                ShellPipeline.Token(lexeme: "a", wasQuoted: false),
                ShellPipeline.Token(lexeme: "\n", wasQuoted: false),
                ShellPipeline.Token(lexeme: "git", wasQuoted: false),
            ])
        )
        #expect(truncated.program == "echo")
        #expect(truncated.args == ["a"])
    }
}

// MARK: - Property tests (seeded, deterministic)

@Suite struct ShellPipelineTokenPropertyTests {
    /// Round-trip: re-emitting lexemes (quoting words with whitespace,
    /// newlines as newlines) and retokenizing yields identical tokens.
    /// The grant-key tokens only: the generator writes backticks and `$`
    /// inside double quotes, which bash reads as substitutions, so the
    /// parse-based `tokenize` rightly reads these texts differently.
    @Test(arguments: [tokenizers[0]])
    func tokenize_roundTrip(tokenize: Tokenizer) {
        var rng = SplitMix64(seed: 0x29F1_8C88_543A_9B11)
        for _ in 0..<500 {
            let lexemes = randomLexemes(rng: &rng)
            let emitted = emit(lexemes: lexemes, rng: &rng, trailingSeparator: true)
            let tokens = tokenize.run(emitted.text)
            #expect(tokens.map(\.lexeme) == emitted.expected, "text: \(emitted.text.debugDescription)")
            let requoted = emit(
                lexemes: tokens.map(\.lexeme),
                rng: &rng,
                trailingSeparator: false,
                newlineSeparators: false
            )
            #expect(
                tokenize.run(requoted.text) == tokens,
                "requoted: \(requoted.text.debugDescription)"
            )
        }
    }

    /// Differential fuzz: randomized adversarial inputs give the grant-key
    /// tokens of the legacy byte loop on lexeme and both provenance flags.
    /// A failure is shrunk to the fewest pieces that still disagree.
    @Test func grantKeyTokens_differentialParity() {
        let alphabet = Array("aZ0-_/. ").map(String.init)
            + ["\"", "'", "$", "(", ")", "`", "\t", "\n", "\r", ";", "|", "&", "<", ">",
               "$(", "$'", "''", "\"\"", "é", "世"]
        let inputs = Gen.element(of: alphabet).array(count: 0...40)
        let found = Property.counterexample(
            inputs, seed: 0xC0FF_EE11_1979_0109, iterations: 2000, shrink: Shrink.array
        ) { pieces in
            parityHolds(pieces.joined())
        }
        if let found {
            Issue.record("grant-key tokens differ from the legacy byte loop: \(found)")
            expectParity(found.value.joined())
        }
    }
}

/// Random lexemes over a metachar-safe alphabet: no quote characters, so
/// double-quoting words with whitespace re-emits them losslessly. May
/// include interior spaces and empty words to exercise quoting on re-emit.
private func randomLexemes(rng: inout SplitMix64) -> [String] {
    let pieces = ["a", "Z", "0", "-", "_", ".", "/", "=", ":", ",", "+", "@", "%",
                  "$", "(", ")", "`", ";", "|", "&", "<", ">", "{", "}", "é", "世"]
    let count = rng.below(7)
    return (0..<count).map { _ in
        if rng.below(20) == 0 { return "" }
        var word = ""
        for _ in 0..<rng.below(8) {
            word += pieces[rng.below(pieces.count)]
            if rng.below(12) == 0 { word += " " }
        }
        return word.trimmingCharacters(in: [" "])
    }
}

/// Emits `lexemes` as shell text, tracking the expected token stream:
/// one `"\n"` token wherever a separator run contained a newline (runs
/// collapse, matching the tokenizer), plus the literal lexemes.
private func emit(
    lexemes: [String],
    rng: inout SplitMix64,
    trailingSeparator: Bool,
    newlineSeparators: Bool = true
) -> (text: String, expected: [String]) {
    // The re-emit pass joins with spaces/tabs only: newline separators would
    // inject structural tokens absent from the input stream.
    let separators = newlineSeparators
        ? [" ", "  ", "\t", "\n", " \n ", "\r\n", "\r", " \t "]
        : [" ", "  ", "\t", " \t "]
    var out = ""
    var expected: [String] = []
    for (index, lexeme) in lexemes.enumerated() {
        if index > 0 {
            let separator = separators[rng.below(separators.count)]
            out += separator
            if separatorHasNewline(separator) {
                expected.append("\n")
            }
        }
        out += quoteIfNeeded(lexeme)
        expected.append(lexeme)
    }
    if trailingSeparator, rng.below(4) == 0 {
        let separator = separators[rng.below(separators.count)]
        out += separator
        if separatorHasNewline(separator) {
            expected.append("\n")
        }
    }
    return (out, expected)
}

/// Scalar-based: `"\r\n"` is one `Character`, so grapheme iteration and
/// the `Character` overload of `contains` both miss it.
private func separatorHasNewline(_ separator: String) -> Bool {
    separator.unicodeScalars.contains("\n") || separator.unicodeScalars.contains("\r")
}

private func quoteIfNeeded(_ lexeme: String) -> String {
    if lexeme == "\n" { return "\n" }
    if lexeme.isEmpty { return "\"\"" }
    // Unterminated backtick / $() captures swallow following separators when
    // raw, so force quotes (lexemes never contain `"`, keeping this lossless).
    if lexeme.contains("`") || lexeme.contains("$(") { return "\"\(lexeme)\"" }
    if lexeme.contains(where: { $0.isWhitespace }) { return "\"\(lexeme)\"" }
    return lexeme
}

/// Frozen pre-facade tokenizer (main's byte loop, verbatim). The
/// differential oracle for `ShellPipeline.grantKeyTokens`: never evolve this to
/// match production — a mismatch here is a production regression.
/// Source: `Normalize.tokenizeCommand` at the T4 merge base.
private struct LegacyToken {
    var decoded: String
    var wasQuoted: Bool
    var wasAnsiC: Bool = false
}

private func legacyTokenizeCommand(_ text: String) -> [LegacyToken] {
    var tokens: [LegacyToken] = []
    let utf8 = text.utf8
    var index = utf8.startIndex

    while index < utf8.endIndex {
        var emittedNewline = false
        while index < utf8.endIndex {
            if let width = newlineWidth(utf8, at: index) {
                if emittedNewline == false {
                    tokens.append(LegacyToken(decoded: "\n", wasQuoted: false))
                    emittedNewline = true
                }
                index = utf8.index(index, offsetBy: width)
                continue
            }
            let width = whitespaceLength(utf8, at: index)
            if width == 0 { break }
            index = utf8.index(index, offsetBy: width)
        }
        guard index < utf8.endIndex else { break }

        let tokenStart = index
        var decoded = ""
        var wasQuoted = false
        var wasAnsiC = false

        while index < utf8.endIndex, whitespaceLength(utf8, at: index) == 0 {
            let byte = utf8[index]
            if byte == UInt8(ascii: "$"),
               utf8.index(after: index) < utf8.endIndex,
               utf8[utf8.index(after: index)] == UInt8(ascii: "(")
            {
                let start = index
                index = utf8.index(after: utf8.index(after: index))
                var depth = 1
                while index < utf8.endIndex, depth > 0 {
                    let current = utf8[index]
                    if current == UInt8(ascii: "(") { depth += 1 }
                    else if current == UInt8(ascii: ")") { depth -= 1 }
                    utf8.formIndex(after: &index)
                }
                decoded.append(contentsOf: text[start..<index])
                continue
            }
            if byte == UInt8(ascii: "$"),
               utf8.index(after: index) < utf8.endIndex,
               utf8[utf8.index(after: index)] == UInt8(ascii: "'")
            {
                wasQuoted = true
                wasAnsiC = true
                utf8.formIndex(after: &index)
                utf8.formIndex(after: &index)
                let innerStart = index
                while index < utf8.endIndex, utf8[index] != UInt8(ascii: "'") {
                    utf8.formIndex(after: &index)
                }
                decoded.append("$")
                decoded.append(contentsOf: text[innerStart..<index])
                if index < utf8.endIndex {
                    utf8.formIndex(after: &index)
                }
                continue
            }
            if byte == UInt8(ascii: "`") {
                let start = index
                utf8.formIndex(after: &index)
                while index < utf8.endIndex, utf8[index] != UInt8(ascii: "`") {
                    utf8.formIndex(after: &index)
                }
                if index < utf8.endIndex {
                    utf8.formIndex(after: &index)
                }
                decoded.append(contentsOf: text[start..<index])
                continue
            }
            if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                wasQuoted = true
                utf8.formIndex(after: &index)
                let innerStart = index
                while index < utf8.endIndex, utf8[index] != byte {
                    utf8.formIndex(after: &index)
                }
                decoded.append(contentsOf: text[innerStart..<index])
                if index < utf8.endIndex {
                    utf8.formIndex(after: &index)
                }
                continue
            }
            let runStart = index
            while index < utf8.endIndex, whitespaceLength(utf8, at: index) == 0 {
                let current = utf8[index]
                if current == UInt8(ascii: "`")
                    || current == UInt8(ascii: "\"")
                    || current == UInt8(ascii: "'")
                {
                    break
                }
                if current == UInt8(ascii: "$"),
                   utf8.index(after: index) < utf8.endIndex
                {
                    let next = utf8[utf8.index(after: index)]
                    if next == UInt8(ascii: "(") || next == UInt8(ascii: "'") {
                        break
                    }
                }
                index = nextScalarIndex(utf8, index)
            }
            if index > runStart {
                decoded.append(contentsOf: text[runStart..<index])
            }
        }

        if index > tokenStart {
            tokens.append(LegacyToken(decoded: decoded, wasQuoted: wasQuoted, wasAnsiC: wasAnsiC))
        }
    }
    return tokens
}

// The legacy tokenizer above is the oracle for these tests; production no
// longer scans whitespace or newlines this way, so its byte helpers live here.

/// Unquoted `\n` / `\r\n` / `\r` width. Quoted newlines stay inside the token.
private func newlineWidth(_ utf8: String.UTF8View, at index: String.Index) -> Int? {
    guard index < utf8.endIndex else { return nil }
    let byte = utf8[index]
    if byte == UInt8(ascii: "\n") { return 1 }
    if byte == UInt8(ascii: "\r") {
        let next = utf8.index(after: index)
        if next < utf8.endIndex, utf8[next] == UInt8(ascii: "\n") {
            return 2
        }
        return 1
    }
    return nil
}

private func whitespaceLength(_ utf8: String.UTF8View, at index: String.Index) -> Int {
    let byte = utf8[index]
    if byte < 0x80 {
        switch byte {
        case 9, 10, 11, 12, 13, 32:
            return 1
        default:
            return 0
        }
    }
    var iterator = utf8[index...].makeIterator()
    var decoder = UTF8()
    guard case .scalarValue(let scalar) = decoder.decode(&iterator) else { return 0 }
    return Character(scalar).isWhitespace ? String(scalar).utf8.count : 0
}
