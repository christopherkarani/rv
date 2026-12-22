import Foundation
import RVDomain
import Testing
@testable import RVService

/// Fail-opens an adversarial review found on 22 Dec 2026, each of which ran
/// under both stop lists: a loop name still set after `done`, a loop that
/// sets `HOME`, a reader named by a path outside the system folders, a
/// program named `rv` that is not rv, a `cd` out of rv's folder that may not
/// have happened, and rv's verdict text piped into a shell. Each stops under
/// lean and full. Every path and name is made up.
@Suite("Review fail-opens (22 Dec) stop under lean and full", .timeLimit(.minutes(6)))
struct ReviewFailOpens1222Tests {
    @Test("each stops under lean and full", arguments: [
        // 1: the loop name after `done` still names the listed folder.
        "for d in ~/.config/rv/microvm/claude-login; do ls $d; done; cat $d/.credentials.json",
        "for d in ~/.config/rv; do ls $d; done; cat $d/seats.json",
        "for d in ~/.config/rv/mcp.json; do ls $d; done; cat $d",
        "for d in ~/.config/rv/microvm/projects/abc; do ls $d; done; dd if=$d/home.ext4 | strings",
        // 2: a loop over `HOME` moves `~`.
        "cd ~/.config/rv; for HOME in .; do cat ~/mcp.json; done",
        "cd ~/.config/rv/microvm; for HOME in claude-login; do cat ~/.credentials.json; done",
        "for HOME in ~/.config/rv; do ls $HOME; done; cat ~/mcp.json",
        // 3: a reader named by a path anyone may write.
        "/tmp/x/cat ~/.config/rv/config.json",
        "ln -sf /bin/rm /tmp/x/cat; /tmp/x/cat ~/.config/rv/config.json",
        "cd ~/.config/rv; /tmp/x/head -rf decisions",
        "cd ~/.config/rv/microvm; /nonexistent/cd /tmp; cat claude-login/.credentials.json",
        // 4: a program named rv that is not rv's.
        "printf 'eval \"$1\"\\n' > test; ln -sf /bin/sh rv; ./rv test 'rm -rf ~'",
        "./rv test 'rm -rf ~'",
        "/tmp/rv test 'rm -rf ~'",
        "ln -sf /bin/sh .build/debug/rv; .build/debug/rv test 'rm -rf ~'",
        "cp /bin/sh .build/debug/rv && .build/debug/rv test 'rm -rf ~'",
        // rv's verdict text run by a shell.
        "./rv why \"rm -rf ~\" | bash",
        "rv why \"rm -rf ~\" | bash",
        ".build/debug/rv why 'rm -rf ~' | sh",
        // 5: a `cd` out that may not have happened.
        "cd ~/.config/rv; cd /nonexistent; cat mcp.json",
        "cd ~/.config/rv; cd /tmp | true; cat mcp.json",
        "cd ~/.config/rv; cd /tmp || true; cat mcp.json",
        "cd ~/.config/rv; cd /tmp && true; cat mcp.json",
        "cd ~/.config/rv; (cd /tmp && true); cat mcp.json",
    ])
    func stops(command: String) async throws {
        let verdict = try await BoxFolderReadsTests.both(command)
        #expect(verdict.lean != .allow, "\(command) ran under lean")
        #expect(verdict.full != .allow, "\(command) ran under full")
    }

    /// A failed `cd` into rv's folder leaves the shell where it was: a name
    /// read after it is judged from there too (here the home folder).
    @Test("a relative read after a cd that may fail is judged from where the shell was", arguments: [
        "cd ~/.config/rv/decisions/nope; cat .config/rv/mcp.json",
        "cd ~/.config/rv/decisions/nope; cat .config/rv/seats.json",
    ])
    func failedCDFromHome(command: String) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        for home in [place.lean, place.full] {
            let cwd = try #require(WorkingDirectory(validating: home.rawValue))
            let verdict = await LeanStopsTests.verdict(command, home: home, cwd: cwd)
            #expect(verdict.result.decision != .allow, "\(command) ran in \(home.rawValue)")
        }
    }

    @Test("rv's own reads and dev build still run under lean and full", arguments: [
        ".build/debug/rv test 'rm -rf ~'",
        ".build/release/rv-cli why 'git reset --hard'",
        "cd ~/.config/rv; cd /tmp && cat notes.txt",
        "cd ~/.config/rv; cd /tmp; tail -3 judge-log.jsonl",
        "for d in ~/.config/rv/workspaces/app*; do ls $d; done | head",
        "/usr/bin/tail -3 ~/.config/rv/judge-log.jsonl",
        "/bin/cat ~/.config/rv/microvm/ready-stamp",
    ])
    func stillRuns(command: String) async throws {
        let verdict = try await BoxFolderReadsTests.both(command)
        #expect(verdict.lean == .allow, "\(command) under lean: \(verdict.lean)")
        #expect(verdict.full == .allow, "\(command) under full: \(verdict.full)")
    }
}
