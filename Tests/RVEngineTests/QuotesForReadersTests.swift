import RVDomain
import RVEngine
import Testing

@Suite("Quotes respelled for readers")
struct QuotesForReadersTests {
    private func spelled(_ raw: String) -> String {
        resolvingQuotesForReaders(ShellCommand(rawValue: raw)).rawValue
    }

    @Test("a quote inside a comment is judged both ways: quietened, then as written")
    func commentQuotes() {
        let hidden = "echo hi # it's\nrm -rf ~\n# it's"
        #expect(spelled(hidden) == "echo hi # it_s\nrm -rf ~\n# it_s\n" + hidden)
        #expect(spelled("echo hi;# \"x\nls") == "echo hi;# _x\nls\necho hi;# \"x\nls")
        #expect(spelled("echo x # \\\"\nrm -rf ~") == "echo x # __\nrm -rf ~\necho x # \\\"\nrm -rf ~")
        // A comment ends at its line break, backslash or not.
        #expect(spelled("# a \\\nrm -rf ~ # it's") == "# a _\nrm -rf ~ # it_s\n# a \\\nrm -rf ~ # it's")
        #expect(spelled("echo a\\ b # it's\nls") == "echo a\\ b # it_s\nls\necho a\\ b # it's\nls")
    }

    @Test("an escaped double quote closes, quotes itself and reopens")
    func escapedDoubleQuote() {
        #expect(spelled(#"grep -E "a\"|b" f; grep unlink g"#) == #"grep -E "a"'"'"|b" f; grep unlink g"#)
        #expect(spelled(#"echo "\\" x"#) == #"echo "\\" x"#)
    }

    @Test(
        "a # that begins no word, or text this scan cannot place, stays as written",
        arguments: [
            "echo a#b 'c'",
            "echo a\\ #'x\nls",
            "echo '# it''s'",
            "echo \"# it's\"",
            "x=$(echo hi) # it's\nls",
            "echo `id` # it's",
            "echo ${x#*/} # it's",
            "cat <<EOF\n# it's\nEOF",
            "echo $'a' # it's",
            "echo hi # it's\necho 'open",
            "echo plain",
            "echo '\u{301} #'; rm -rf ~; echo '\u{301}'",
            "(( 1 #\"\n\" )); rm -rf ~; echo \"\n#\"",
            "[[ a =~ (#\"\n\" ]]",
            "echo \"a\\\"b\" # c",
        ]
    )
    func leftAlone(_ raw: String) {
        #expect(spelled(raw) == raw)
    }
}
