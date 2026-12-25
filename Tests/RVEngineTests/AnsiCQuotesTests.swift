import RVDomain
import RVEngine
import Testing

@Suite("ANSI-C quotes written single-quoted")
struct AnsiCQuotesTests {
    private func decoded(_ raw: String) -> String {
        resolvingAnsiCQuotes(ShellCommand(rawValue: raw)).rawValue
    }

    @Test("escapes that make one ASCII byte decode in place")
    func decodes() {
        #expect(decoded(#"sed -E $'s/\x1b\\[[0-9;]*m//g' f"#) == "sed -E 's/\u{1b}\\[[0-9;]*m//g' f")
        #expect(decoded(#"printf $'a\tb\n'"#) == "printf 'a\tb\n'")
        #expect(decoded(#"echo $'it\'s'"#) == #"echo 'it'\''s'"#)
        #expect(decoded(#"echo $'a\001\x7f'"#) == "echo 'a\u{01}\u{7f}'")
        // `$'` inside single quotes is text.
        #expect(decoded(#"echo '$'\''x'"#) == #"echo '$'\''x'"#)
    }

    @Test(
        "anything this decoding can't place stays as written",
        arguments: [
            #"echo $'\c@'"#,
            #"echo $'\u00e9'"#,
            #"echo $'\U0001F600'"#,
            #"echo $'\x00'"#,
            #"echo $'\0'"#,
            #"echo $'\xff'"#,
            // A numeric escape that spells a printable character hides a word.
            #"bash -c $'\x6c\x73'"#,
            #"echo $'\101'"#,
            #"echo $'\q'"#,
            #"echo $'open"#,
            #"echo "$'x'""#,
            "cat <<E\n$'x'\nE",
            "echo `echo $'x'`",
            #"echo "$(echo $'x')""#,
            // `$$` is the pid; the quote after it has no escapes.
            #"echo $$'\'; cd ../other; echo '\'"#,
        ]
    )
    func staysAsWritten(raw: String) {
        #expect(decoded(raw) == raw, "\(raw)")
    }
}
