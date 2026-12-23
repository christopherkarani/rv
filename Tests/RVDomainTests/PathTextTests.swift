import Testing
import RVDomain

/// Path words without Foundation's Linux traps (`a//b…`, a bare name).
struct PathTextTests {
    @Test(arguments: [
        ("", "", ""), ("/", "/", "/"), ("//", "/", "/"), ("a", "a", ""), ("a/", "a", ""),
        ("/a", "a", "/"), ("/a/", "a", "/"), ("a/b", "b", "a"), ("a/b/", "b", "a"), ("a//b", "b", "a"),
        ("a//b/c", "c", "a/b"), ("/a//b//", "b", "/a"), ("~/x/y.py", "y.py", "~/x"), ("./x", "x", "."),
        ("../x/", "x", ".."), ("a//b…", "b…", "a"), ("é", "é", ""), ("é//x/ü", "ü", "é/x"),
    ])
    func lastAndParent(_ row: (path: String, last: String, parent: String)) {
        #expect(PathText.lastComponent(row.path) == row.last, "\(row.path)")
        #expect(PathText.deletingLastComponent(row.path) == row.parent, "\(row.path)")
    }

    @Test func extensions() {
        #expect(PathText.pathExtension("a.tar.gz") == "gz")
        #expect(PathText.pathExtension("/x/y.PY") == "PY")
        #expect(PathText.pathExtension(".zshrc") == "")
        #expect(PathText.pathExtension("Makefile") == "")
        #expect(PathText.pathExtension("a//b….txt") == "txt")
    }

    /// The word that stopped rvd on Linux goes through redaction.
    @Test func redactionReadsTheWordThatTrappedFoundation() {
        #expect(CommandLineRedaction.redact("echo a//b…").contains("a//b…"))
    }
}
