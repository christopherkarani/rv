import Testing
import RVDomain
@testable import RVEngine

/// A `}`, `done`, `fi` or `esac` read on (`| xargs cat`) keeps a log or
/// listing read inside the group it closes, but one past no opener closes
/// nothing around the read: a later loop (`&& for … done`) or `done` as an
/// argument (`echo done >&2`). Build 35 ran these; main's group-close check
/// (2fdbc352) read every later close. Every path and name is made up.
@Suite("rv-log reads before a later loop or done")
struct RVLogGroupCloseTests {
    static let landings = "tail -2 ~/.config/rv/box-landings.jsonl | cut -c1-220"

    static let runRows: [String] = [
        landings + " && for f in a b; do echo $f; done",
        landings + " && echo done >&2",
        "git status; " + landings + "; echo done >&2",
        landings + "; if true; then echo ok; fi > /tmp/rv-b36-out",
        "ls ~/.config/rv | head -3 && echo done | cat",
    ]

    static let stopRows: [String] = [
        "{ " + landings + "; } | xargs cat",
        "{ " + landings + "; echo done; } | xargs cat",
        "for d in a; do " + landings + "; done | xargs cat",
        "if true; then " + landings + "; fi | xargs cat",
        "while true; do " + landings + "; break; done > /tmp/rv-b36-x; xargs cat < /tmp/rv-b36-x",
        "f() { " + landings + "; }; f | xargs cat",
        "{ ls ~/.config/rv; } | xargs cat",
        "for d in a; do ls ~/.config/rv; done | xargs cat",
    ]

    @Test("a close past no opener keeps no read", arguments: runRows)
    func readsRun(command: String) {
        #expect(RVConfigReadShapesTests.denied(command) == false, "\(command)")
    }

    @Test("a group the read sits in, read on, still stops", arguments: stopRows)
    func groupsStop(command: String) {
        #expect(RVConfigReadShapesTests.denied(command), "\(command)")
    }

    @Test("an opener anywhere before the read keeps the close check")
    func openerWordsCount() {
        #expect(SecretPathGuard.opensNoGroup("git status; ") == true)
        #expect(SecretPathGuard.opensNoGroup("{ ") == false)
        #expect(SecretPathGuard.opensNoGroup("while read x; do ") == false)
        #expect(SecretPathGuard.opensNoGroup("f(){ ") == false)
        #expect(SecretPathGuard.opensNoGroup("echo \"a { b\"; ") == false)
    }
}
