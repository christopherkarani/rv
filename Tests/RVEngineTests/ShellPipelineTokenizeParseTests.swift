import Testing
@testable import RVEngine

/// `ShellPipeline.tokenize` follows the shell parse: words end where bash
/// ends them, and quotes and backslashes are removed as bash removes them.
/// The grant-key tokens (`grantKeyTokens`) keep the old reading; the
/// matching view is built from those, so these goldens never move a key.
@Suite struct ShellPipelineTokenizeParseTests {
    struct Case: Sendable, CustomTestStringConvertible {
        var input: String
        var lexemes: [String]
        var quoted: [Bool]? = nil
        var testDescription: String { input.debugDescription }
    }

    static let cases: [Case] = [
        // A blank inside a word does not split it.
        Case(input: #"cat a\ b"#, lexemes: ["cat", "a b"], quoted: [false, true]),
        Case(input: #"echo "$(echo "x y")" z"#, lexemes: ["echo", #"$(echo "x y")"#, "z"]),
        Case(input: "echo $(a b) c", lexemes: ["echo", "$(a b)", "c"], quoted: [false, false, false]),
        Case(input: "echo `a b` c", lexemes: ["echo", "`a b`", "c"]),
        // A `\"` outside quotes does not open a quote.
        Case(input: #"echo \"a b"#, lexemes: ["echo", #""a"#, "b"]),
        // Backslashes are removed as bash removes them.
        Case(input: #"git pu\sh -f"#, lexemes: ["git", "push", "-f"], quoted: [false, true, false]),
        Case(input: #"echo "a\"b" "a\x" "a\\b" "\$x""#, lexemes: ["echo", #"a"b"#, #"a\x"#, #"a\b"#, "$x"]),
        Case(input: #"bash -c 'git reset --'\''hard'\'''"#, lexemes: ["bash", "-c", "git reset --'hard'"]),
        // `\` + newline is removed: inside a word it joins, between words
        // it is a blank, not a command separator.
        Case(input: "git pus\\\nh -f", lexemes: ["git", "push", "-f"], quoted: [false, false, false]),
        Case(input: "git push \\\n -f", lexemes: ["git", "push", "-f"]),
        Case(input: "echo \"a\\\nb\"", lexemes: ["echo", "ab"]),
        // A real newline is still one structural token.
        Case(input: "echo a\n\nb", lexemes: ["echo", "a", "\n", "b"]),
        // Operators glued to a word stay in it; ANSI-C keeps its `$`.
        Case(input: "a;b", lexemes: ["a;b"]),
        Case(input: "ls 2>/dev/null", lexemes: ["ls", "2>/dev/null"]),
        Case(input: #"rm $'-\x72f' /"#, lexemes: ["rm", #"$-\x72f"#, "/"], quoted: [false, true, false]),
        // Single quotes keep backslashes.
        Case(input: #"echo 'a\b'"#, lexemes: ["echo", #"a\b"#]),
        // A comment ends at its newline: a `\` there joins nothing.
        Case(input: "echo hi # note \\\ncat ~/.ssh/id_rsa", lexemes: ["echo", "hi", "#", "note", "\\", "\n", "cat", "~/.ssh/id_rsa"]),
        // A backslash with nothing after it is a literal backslash.
        Case(input: "printf %s a\\", lexemes: ["printf", "%s", "a\\"]),
    ]

    @Test(arguments: cases)
    func tokenizeFollowsTheParse(_ example: Case) {
        let tokens = ShellPipeline.tokenize(example.input)
        #expect(tokens.map(\.lexeme) == example.lexemes)
        if let quoted = example.quoted {
            #expect(tokens.map(\.wasQuoted) == quoted)
        }
    }

    /// The redirect flags read the raw word, as the grant-key tokens do:
    /// a bare `>` marks its target, a quoted `>` is data.
    @Test func redirectTargetsStayStructural() {
        let tokens = ShellPipeline.tokenize(#"echo hi > "/tmp/x" "a>b""#)
        #expect(tokens.map(\.lexeme) == ["echo", "hi", ">", "/tmp/x", "a>b"])
        #expect(tokens.map(\.isRedirectStructural) == [false, false, true, true, false])
    }

    /// The analysis view keeps the quotes around quoted text a second
    /// tokenize would misread: a backslash, a quote, an operator.
    @Test func analysisViewKeepsQuotedEscapesQuoted() {
        for (input, lexemes) in [
            (#"rm -rf '\' /home/u/other"#, ["rm", "-rf", "\\", "/home/u/other"]),
            (#"rm -rf "'" /home/u/other"#, ["rm", "-rf", "'", "/home/u/other"]),
            (#"tee -- ';' f"#, ["tee", "--", ";", "f"]),
        ] {
            let view = ShellPipeline.analysisView(of: input)
            #expect(ShellPipeline.tokenize(view).map(\.lexeme) == lexemes, "\(input) -> \(view)")
        }
    }

    /// Commands written plainly tokenize as the grant-key tokens do.
    @Test func plainCommandsMatchTheGrantKeyTokens() {
        for input in [
            "git push --force origin main", #"rm -- "a b" 'c"d' --force"#, "echo a | xargs rm",
            "git commit -m 'fix: x' && git push", "cd /tmp; ls -la", #"FOO=bar "git" reset --'hard'"#,
        ] {
            #expect(ShellPipeline.tokenize(input) == ShellPipeline.grantKeyTokens(input), "\(input)")
        }
    }
}
