import Foundation
import Testing
@testable import RVIsolation

@Suite("Claude's resume lines in a box's output")
struct ClaudeResumeHintTests {
    static let id = "38d18e77-4e63-4db2-a4a6-1d532ffd8332"
    /// The tail Claude 2.1.345 wrote at exit, byte for byte: leaving the
    /// alternate screen, then its two lines.
    static let exitTail = "\u{1B}[?1049l\u{1B}[<u\u{1B}(B\u{0F}\u{1B}[0m\u{1B}[?25h\u{1B}7\u{1B}[r\u{1B}8\r\n"
    static let hint = "Resume this session with:\r\nclaude --resume \(id)\r\n"

    static func run(_ chunks: [String]) -> (shown: String, id: String?) {
        var filter = ClaudeResumeHint()
        var shown = Data()
        for chunk in chunks { shown.append(filter.pass(Data(chunk.utf8))) }
        shown.append(filter.drain())
        return (String(decoding: shown, as: UTF8.self), filter.sessionID)
    }

    @Test("the two lines go, everything around them stays, and the id is kept")
    func dropsTheHint() {
        let result = Self.run(["work\r\n" + Self.exitTail + Self.hint])
        #expect(result.shown == "work\r\n" + Self.exitTail)
        #expect(result.id == Self.id)
    }

    @Test("split at every byte, the result is the same")
    func dropsTheHintAcrossChunks() {
        let whole = "work\r\n" + Self.exitTail + Self.hint
        let result = Self.run(whole.map(String.init))
        #expect(result.shown == "work\r\n" + Self.exitTail)
        #expect(result.id == Self.id)
    }

    @Test("launch flags ahead of --resume, colour, and -r are Claude's line too")
    func readsTheCommandsVariants() {
        let flagged = Self.run(["Resume this session with:\r\n\u{1B}[2mclaude --chrome --debug --resume \(Self.id)\u{1B}[0m\r\n"])
        #expect(flagged.shown.isEmpty)
        #expect(flagged.id == Self.id)
        let short = Self.run(["Resume this session with:\r\nclaude -w tree -r \(Self.id.uppercased())\r\n"])
        #expect(short.shown.isEmpty)
        #expect(short.id == Self.id)
    }

    @Test("a header with something else under it goes out untouched")
    func keepsALookalike() {
        let text = "Resume this session with:\r\nnot a command\r\n"
        #expect(Self.run([text]) == (text, nil))
        let noID = "Resume this session with:\r\nclaude --resume\r\n"
        #expect(Self.run([noID]) == (noID, nil))
        let other = "Resume this session with:\r\nmytool --resume \(Self.id)\r\n"
        #expect(Self.run([other]) == (other, nil))
    }

    @Test("ordinary output is never held back")
    func passesOrdinaryOutputAtOnce() {
        var filter = ClaudeResumeHint()
        let screen = Data("\u{1B}[2K\u{1B}[1G> type here".utf8)
        #expect(filter.pass(screen) == screen)
        // Only a line that could still become the header waits.
        #expect(filter.pass(Data("\r\nResume".utf8)) == Data("\r\n".utf8))
        #expect(filter.drain() == Data("Resume".utf8))
        #expect(filter.sessionID == nil)
    }

    @Test("a header whose next line never ends goes out once it is too long to be one")
    func givesUpOnAnEndlessLine() {
        var filter = ClaudeResumeHint()
        #expect(filter.pass(Data("Resume this session with:\r\n".utf8)).isEmpty)
        let long = String(repeating: "x", count: ClaudeResumeHint.maxHeld + 1)
        let shown = String(decoding: filter.pass(Data(long.utf8)), as: UTF8.self)
        #expect(shown == "Resume this session with:\r\n" + long)
    }

    @Test("a word that ends in a double slash and one character is only a word")
    func readsAWordAfterADoubleSlash() {
        #expect(ClaudeResumeHint.codexSession(Data("//é resume \(Self.id)".utf8)) == nil)
        #expect(ClaudeResumeHint.resumedSession(Data("//é --resume \(Self.id)".utf8)) == nil)
        #expect(ClaudeResumeHint.resumedSession(Data("/bin//claude --resume \(Self.id) //é".utf8)) == Self.id)
    }
}
