import RVDomain
import Testing

@Suite("Relative paths")
struct RelativePathTests {
    @Test("the folder of a relative path", arguments: [
        ("src/main.py", "src"), ("a/b/c", "a/b"), ("main.py", ""), ("", ""),
        // One character: what Foundation stops the program on, on Linux.
        ("a", ""), ("é", ""), (".", ""), ("a/b", "a"), ("é/b", "é"),
        // A mark that joins the slash into one character is still a slash.
        ("src/\u{301}x", "src"),
    ])
    func folder(path: String, folder: String) {
        #expect(path.folderOfRelativePath == folder)
    }
}
