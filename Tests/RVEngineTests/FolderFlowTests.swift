import RVDomain
import Testing
@testable import RVEngine

/// The folders each command of a text may run in: `cd ~ || cd /repo; rm -r x`
/// was read in the folder of the last `cd` alone.
@Suite("Folder flow")
struct FolderFlowTests {
    /// Where every `x` of `text` runs, from `/repo` with the home `/h`.
    /// `?` is a folder rv cannot name.
    private func folders(_ text: String) -> [String] {
        let context = FilesystemAnalysisContext(
            workingDirectory: WorkingDirectory(validating: "/repo"), repositoryRoot: RepositoryRoot(validating: "/repo"),
            homeDirectory: HomePath(validating: "/h"))
        return readFilesystemSegments([text], context: context).filter { $0.words.first == "x" }
            .map { $0.context.workingDirectory?.rawValue ?? "?" }
    }

    @Test(arguments: [
        ("cd a; x", ["/repo/a"]),
        ("cd a && cd b && x", ["/repo/a/b"]),
        // One of two runs, and the second from where the first left off.
        ("cd ~ || cd /repo; x", ["/h", "/repo"]),
        ("cd a || cd b; x", ["/repo/a", "/repo/b"]),
        ("cd a || cd b || cd c; x", ["/repo/a", "/repo/b", "/repo/c"]),
        ("cd ~ || x", ["/repo"]),
        ("cd a && make || x", ["/repo/a"]),
        ("cd a && echo y || x", ["/repo", "/repo/a"]),
        ("cd ~ && false || cd /tmp; x", ["/h", "/tmp"]),
        ("cd ~ || true; x", ["/h", "/repo"]),
        ("cd ~ || pushd b; popd; x", ["/h", "/repo"]),
        // What leaves the text does not reach the next command.
        ("cd /tmp/w || exit 1; x", ["/tmp/w"]),
        ("cd /tmp/w || { echo no; exit 1; }; x", ["/tmp/w"]),
        ("if ! cd /tmp/w; then echo no; exit 1; fi; x", ["/tmp/w"]),
        ("f() { cd /tmp/w || return 1; x; }; f", ["/repo", "/tmp/w"]),
        // `return` outside a function, and `exit` with too much, go on.
        ("cd /tmp/w || return 1; x", ["/tmp/w", "/repo"]),
        ("cd /tmp/w || exit 1 2; x", ["/tmp/w", "/repo"]),
        // Nothing reaches it, and it is still read.
        ("cd a; exit; x", ["/repo/a"]),
        ("exit; cd a; x", ["/repo/a"]),
    ])
    func chains(text: String, expected: [String]) {
        #expect(Set(folders(text)) == Set(expected), "\(folders(text)): \(text)")
    }

    @Test(arguments: [
        "(cd a/b; ls); x", "(cd a/b && ls) && x", "(cd a/b) > log; x", "cd a/b | cat; x", "ls | cat; x",
        "cd a/b & x", "cd a/b && ls & x", "V=$(cd a/b && pwd); x", "echo $(cd a/b && pwd); x", "echo `cd a/b`; x",
        "bash -c 'cd a/b && ls'; x", "sudo bash -c 'cd a/b'; x", "sudo cd a/b; x", "f() { cd a/b; }; x",
        "( if y; then cd a/b; fi ); x", "x $(cd a/b)", "for f in $(cd a/b; ls); do x; done",
    ])
    func aMoveInAnotherShellEndsWithIt(text: String) {
        #expect(folders(text) == ["/repo"], "\(folders(text)): \(text)")
    }

    @Test(arguments: [
        ("{ cd a; ls; }; x", ["/repo/a"]),
        ("command cd a; x", ["/repo/a"]),
        ("time cd a; x", ["/repo/a"]),
        ("(cd a; x)", ["/repo/a"]),
        ("bash -c 'cd a && x'", ["/repo/a"]),
        ("cd a; bash -c 'cd b && x'; x", ["/repo/a/b", "/repo/a"]),
        ("cd a; echo $(x)", ["/repo/a"]),
        ("env -C /tmp bash -c 'cd w; x'", ["/tmp/w"]),
        // zsh runs the last part of a pipeline in this shell.
        ("ls | cd a; x", ["/repo", "/repo/a"]),
    ])
    func aMoveInThisShellStays(text: String, expected: [String]) {
        #expect(Set(folders(text)) == Set(expected), "\(folders(text)): \(text)")
    }

    @Test(arguments: [
        ("if y; then cd ~; else cd a; fi; x", ["/h", "/repo/a"]),
        ("if y; then cd ~; elif z; then cd a; fi; x", ["/h", "/repo/a", "/repo"]),
        ("if y\nthen\n  cd ~\nelse\n  cd a\nfi\nx", ["/h", "/repo/a"]),
        ("if cd a; then x; fi", ["/repo/a"]),
        ("if cd a; then :; else x; fi", ["/repo"]),
        ("if cd a; then :; else :; fi; x", ["/repo/a", "/repo"]),
        ("[ -d a ] && cd a; x", ["/repo/a", "/repo"]),
        ("[[ -d a && -d b ]] && cd a; x", ["/repo/a", "/repo"]),
        ("[ -d a ] && cd a || exit 1; x", ["/repo/a"]),
        ("case $y in a) cd ~;; b|c) cd a;; esac; x", ["/h", "/repo/a", "/repo"]),
        ("case $y in\n  a)\n    cd ~\n    ;;\n  *) x ;;\nesac", ["/repo"]),
        ("case $y in a) cd ~ ;& b) x;; esac", ["/repo", "/h"]),
        ("if y; then if z; then cd a; fi; x; fi; x", ["/repo/a", "/repo"]),
    ])
    func branches(text: String, expected: [String]) {
        #expect(Set(folders(text)) == Set(expected), "\(folders(text)): \(text)")
    }

    @Test(arguments: [
        ("for i in 1 2; do cd a; x; cd ..; done; x", ["/repo/a", "/repo"]),
        ("for i in 1 2; do cd /tmp; done; x", ["/tmp", "/repo"]),
        ("while y; do cd ~; break; done; x", ["/h", "/repo"]),
        ("while y; do z || { cd ~; continue; }; x; done", ["/repo", "/h"]),
        ("until cd a; do sleep 1; done; x", ["/repo/a"]),
        ("while read -r f; do echo $f; done < list; x", ["/repo"]),
        ("while y; do x; cd ..; done", ["/repo", "/"]),
    ])
    func loops(text: String, expected: [String]) {
        #expect(Set(folders(text)) == Set(expected), "\(folders(text)): \(text)")
    }

    /// Each round leaves another folder: rv names none for what follows.
    @Test(arguments: [
        "for i in 1 2 3; do cd sub; done; x", "for d in */; do cd \"$d\"; x; done",
        "f() { cd ..; f; }; f; x", "cd $D || cd a; x",
        // A structure rv cannot follow.
        "if y; then cd a; x", "cd a; done; x", "fi; cd a; x",
    ])
    func aFolderRVCannotFollowIsUnknown(text: String) {
        #expect(folders(text).contains("?"), "\(folders(text)): \(text)")
    }

    @Test(arguments: [
        ("f() { cd ~; }; cd a; f; x", ["/h"]),
        ("f() { x; }; cd a; f", ["/repo", "/repo/a"]),
        ("function f { cd a; }\nf\nx", ["/repo/a"]),
        ("f() { [ -d a ] || return 0; cd a; }; f; x", ["/repo", "/repo/a"]),
        ("g() { cd ~; }; f() { g; }; f; x", ["/h"]),
    ])
    func aFunctionMovesTheShellWhereItIsCalled(text: String, expected: [String]) {
        #expect(Set(folders(text)) == Set(expected), "\(folders(text)): \(text)")
    }

    /// Text without a `cd` is read where it starts, whatever its shape.
    @Test(arguments: ["done; x", "if y; then x", "case a in b) x", "f() { x; }; f", "echo then; x", "x | fi"])
    func nothingMoves(text: String) {
        #expect(Set(folders(text)) == ["/repo"], "\(folders(text)): \(text)")
    }

    /// The segments and their order are the splitter's.
    @Test(arguments: [
        "a && (b; c) > f | d", "if a; then b; else c; fi", "case $(a) in b) c;; d) e;; esac", "f() { a $(b); }; f",
        "for i in 1 2; do a; done < f", "a `b` && { c; d; } || e &",
    ])
    func everySegmentIsRead(text: String) {
        let read = readFilesystemSegments([text], context: .empty).map(\.whole)
        let segments = splitSegments(text).flatMap(splitSegments)
        #expect(read == segments, "\(read) \(segments)")
    }

    @Test func aLongTextStaysBounded() {
        let calls = (0..<12).map { "f\($0)() { f\($0 + 1); f\($0 + 1); f\($0 + 1); f\($0 + 1); cd a; }" }
        #expect(folders((calls + ["f0", "x"]).joined(separator: "\n")).contains("?"))
        let nested = String(repeating: "if y; then ", count: 5_000) + "cd a; x"
        #expect(folders(nested).contains("?"))
        #expect(folders(String(repeating: "cd a || cd b; ", count: 200) + "x").contains("?"))
    }
}
