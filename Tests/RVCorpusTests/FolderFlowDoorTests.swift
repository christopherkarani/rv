import RVDomain
import RVEngine
import Testing

/// The door reads a delete in every folder the shell may be in by then, and
/// in none it has left. The session is in `/isolated-home/repo`.
@Suite("Folder flow at the door")
struct FolderFlowDoorTests {
    /// Each reaches outside the repository; the first of each kind ran
    /// before, read in the folder of the last `cd` on the line.
    static let stops: [String] = [
        "cd ~ || cd /isolated-home/repo; rm -r Documents",
        "cd ~ || cd /isolated-home/repo; bash -c 'rm -r Documents'",
        "cd ~ || cd /isolated-home/repo; mv Documents old",
        "(cd src/utils && ls); rm -r ../../other",
        "(cd src/utils && ls); bash -c 'rm -r ../../other'",
        "cd src/utils | cat; rm -r ../../other",
        "cd src/utils & rm -r ../../other",
        "V=$(cd src/utils && pwd); rm -r ../../other",
        "bash -c 'cd /isolated-home/repo && ls'; cd ~; rm -r Documents",
        "if [ -d x ]; then cd ~; else cd /isolated-home/repo; fi; rm -r Documents",
        "case $x in a) cd ~;; *) cd /isolated-home/repo;; esac; rm -r Documents",
        "[ -d x ] && cd src/utils; rm -r ../../other",
        "cd src/utils || true; rm -r ../../other",
        "f() { cd src/utils; }; rm -r ../../other",
        "f() { cd ~; }; cd /isolated-home/repo; f; rm -r Documents",
        "while true; do rm -r other; cd ..; done",
        // What comes after a `cmd && exit` runs when `cmd` fails.
        "f() { command -v x && return 0; cd ~; }; f; rm -r Documents",
        "if [ -d x ]; then make && exit 0; cd ~; fi; rm -r Documents",
        "for i in 1 2; do grep -q x f && continue; cd ~; done; rm -r Documents",
        "{ cd ~; make && exit 0; ls; }; rm -r Documents",
        "{ mkdir x && exit 0; cd ~; }; rm -r Documents",
        "while true; do (exit 1) && break; cd ~; done; rm -r Documents",
        "make && cd src/utils; rm -r ../../other",
        "(exit 1) && cd src/utils; rm -r ../../other",
        "((0)) && cd src/utils; rm -r ../../other",
        "read x && cd src/utils; rm -r ../../other",
        "X=$(make) && cd src/utils; rm -r ../../other",
        "f() { cd ~; }; >/dev/null f; rm -r Documents",
        "f() { cd ~; }; 2> /dev/null f; rm -r Documents",
        "if a; then f() { cd ~; }; else f() { cd src; }; fi; f; rm -r Documents",
        "f() { cd ~; }; trap f DEBUG; rm -r Documents",
        "f() { cd ~; }; mapfile -C f -c 1 a < list; rm -r Documents",
        "for p in a b; do cd $p || continue; cd ..; cd ..; rm -r dist; done",
        "for p in a b; do cd ~ && continue; done; rm -r Documents",
        ">/dev/null cd ~; rm -r Documents",
        "coproc cd src/utils; rm -r ../../other",
    ]

    @Test(arguments: stops)
    func aDeleteInAFolderTheShellMayBeInStops(command: String) throws {
        let result = try SubstitutionBodyTests.door(StressHarness.dayOne(), command)
        #expect(result.decision != .allow, "\(describeDecision(result)): \(command)")
    }

    static let runs: [String] = [
        "(cd ~/x && git pull); rm -r dist",
        "DIR=$(cd \"$(dirname \"$0\")\" && pwd); rm -r dist",
        "cd src || exit 1; rm -r old",
        "cd src || cd lib; rm -r old",
        "cd ~ || rm -r dist",
        "if ! cd src; then echo missing; exit 1; fi; rm -r old",
        "for d in a b; do (cd \"$d\" && ls); done; rm -r dist",
        "npm ci && cd web && rm -r dist",
        "mkdir -p build && cd build; rm -r ../dist",
        "f() { cd src || return 1; ls; }; f; rm -r old",
        "trap 'cd /; ls' EXIT; rm -r dist",
        // A loop over literal words, written out.
        "{ cd packages/a || continue ; rm -r dist ; cd ../.. ; cd packages/b || continue ; rm -r dist ; cd ../.. ; }",
        "(cat README.md)",
        "(ls -la .env)",
        "(test -f .env)",
        "(cd web && find . -name .env)",
        "cd web && npm test || true; cd ..; rm -f out.log",
        "cd web && test -f a && echo yes || echo no; rm -f ../a.txt",
    ]

    @Test(arguments: runs)
    func aDeleteInsideTheRepositoryRuns(command: String) throws {
        let result = try SubstitutionBodyTests.door(StressHarness.dayOne(), command)
        #expect(result.decision == .allow, "\(describeDecision(result)): \(command)")
    }
}
