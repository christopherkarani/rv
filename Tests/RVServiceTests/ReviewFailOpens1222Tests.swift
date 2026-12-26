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
        // Second review (22 Dec): rv's verdict text run by a shell
        // after a wrapper or substitution.
        "rv why 'rm -rf ~' | nice sh",
        "rv why 'rm -rf ~' | timeout 9 bash",
        "rv why 'rm -rf ~' | busybox sh",
        "rv why 'rm -rf ~' > >(sh)",
        "rv why 'rm -rf ~' | tee >(sh)",
        "rv why 'rm -rf ~' | $SHELL",
        // Build 36: lean read the parts of these alone, where rv's words are data.
        "rv why 'rm -rf ~' | ${SHELL}",
        "rv why 'rm -rf ~' | \"$SHELL\"",
        "rv test 'git reset --hard' | $SH",
        // `$_`, the last word of the command before.
        "tail -1 ~/.config/rv/judge-log.jsonl; cat ${_%/*}/mcp.json",
        "ls ~/.config/rv/mcp.json; cat $_",
        "for d in ~/.config/rv/mcp.json; do ls $d; done; cat $_",
        "ls -la ~/.config/rv/microvm/projects/abc; cat $_/home.ext4 | strings",
        // `printf -v` sets a name the scan never sees set.
        "for d in ~/.config/rv/mcp.json; do printf -v x %s $d; done; cat $x",
        "cd ~/.config/rv/microvm/projects/abc; for f in vm.json; do printf -v f %s home.ext4; cat $f; done",
        "h=$(echo HO)ME; cd ~/.config/rv; printf -v $h %s \"$PWD\"; cat ~/mcp.json",
        // Back to rv's folder through `cd -`, `$OLDPWD` or `~-`.
        "cd ~/.config/rv && cd /tmp && cd - && cat mcp.json",
        "cd ~/.config/rv && cd /tmp && cd $OLDPWD && cat mcp.json",
        "cd ~/.config/rv && cd /tmp && cat $OLDPWD/mcp.json",
        "cd ~/.config/rv && cd /tmp && cat ~-/mcp.json",
        // A listing read back by `while read`.
        "ls -d ~/.config/rv/mcp.json | while read d; do cat $d; done",
        // zsh's function and alias tables give a reader another body.
        "functions[tail]='command cat $1:h/mcp.json'; tail -3 ~/.config/rv/judge-log.jsonl",
        "aliases[tail]='cat ~/.config/rv/mcp.json #'; tail -3 ~/.config/rv/judge-log.jsonl",
        // rv's words fed to a shell that reads stdin (never-stop proof NEVER-01).
        "echo rv auth github logout | sh",
        "printf 'rv auth github %s --stdin' login | sh",
        "bash <<< 'rv auth github logout'",
        "sh <<'E'\nrv auth github logout\nE",
        // An owner's command handed to a shell runner (never-stop proof GUARD-01).
        "ssh localhost rv usage 500 a day",
        "ssh localhost '${BIN:-/opt/rv/rv} auth github logout'",
        "tmux new -d 'rv upgrade --undo'",
        // An option that names the file a reader opens (review of 3aa523c8).
        "cd ~/.config/rv/microvm; du --files0-from=claude-login/.credentials.json",
        "cd ~/.config/rv; du --files0-from=mcp.json",
        "cd ~/.config/rv; du --files0-from mcp.json",
        "cd ~/.config/rv; du --files0-from=seats.json",
        "cd ~/.config/rv; du --files0-from=homecoming/seats/a.json",
        "cd ~/.config/rv; wc --files0-from=mcp.json",
        "cd ~/.config/rv; sort --files0-from=microvm/claude-login/.credentials.json",
        "cd ~/.config/rv/microvm/projects/abc; wc --files0-from=home.ext4",
        "cd ~/.config/rv; wc --files0-from=workspace-sessions.jsonl",
        "cd ~/.config/rv; ls -la | wc --files0-from=mcp.json",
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
        // A shell fed rv's read-only words, or a program printing rv's words, runs.
        "echo rv status | sh",
        "python3 - <<'E'\nprint('rv auth github logout')\nE",
    ])
    func stillRuns(command: String) async throws {
        let verdict = try await BoxFolderReadsTests.both(command)
        #expect(verdict.lean == .allow, "\(command) under lean: \(verdict.lean)")
        #expect(verdict.full == .allow, "\(command) under full: \(verdict.full)")
    }
}
