import Testing
@testable import RVEngine

/// A grep's quoted pattern is text it matches (`readOnlyGrepPatterns`).
struct GrepPatternsTests {
    @Test func quotedPatternsAreText() {
        #expect(readOnlyGrepPatterns(in: "ps -ax | grep -E \"/.local/bin/rv-(a|b)\" | grep -v grep") == ["/.local/bin/rv-(a|b)"]
            || readOnlyGrepPatterns(in: "ps -ax | grep -E \"/.local/bin/rv-(a|b)\" | grep -v grep").contains("/.local/bin/rv-(a|b)"))
        #expect(readOnlyGrepPatterns(in: "grep -n -A 12 -e 'x/.config/rv' f").contains("x/.config/rv"))
    }

    @Test(arguments: [
        // The same text stands as a path too.
        "grep 'HOME/.local/bin/rv' f; cp x 'HOME/.local/bin/rv'",
        // Unquoted, the shell may rewrite it.
        "grep HOME/.local/bin/rv f",
        // A pattern file rv does not see.
        "grep -f pats HOME/.local/bin/rv",
        // An option rv does not know.
        "grep --frobnicate 'HOME/.local/bin/rv' f",
        // Run through a launcher.
        "xargs grep 'HOME/.local/bin/rv'",
    ])
    func notSetAside(_ line: String) {
        #expect(readOnlyGrepPatterns(in: line).contains("HOME/.local/bin/rv") == false, "\(line)")
    }
}
