import Testing
@testable import RVEngine

/// The ASCII search must answer as the Foundation one it stands in for: a
/// lost word here is a program rv would call data-only.
@Test func wordSearchAnswersAsFoundation() {
    let words = ["unlink", "__import__", "pty", "copy2", "a"]
    let edges = ["", " ", "_", "x", "Z", "9", ".", "(", "\n", "\r\n", "\0", "-", "é", "\u{301}", "🙂"]
    for word in words {
        for before in edges {
            for after in edges {
                for code in [before + word + after, "x" + word + before + word + after, word + word + after,
                             String(word.dropLast()) + after] {
                    #expect(containsWord(code, word) == foundationContainsWord(code, word), "\(code.debugDescription)")
                }
            }
        }
    }
    #expect(containsAnyWord("os.unlink(p)", ["pty", "unlink"]))
    #expect(containsAnyWord("", ["pty"]) == false)
}
