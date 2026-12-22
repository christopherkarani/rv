import Foundation
import RVDomain
import Testing
@testable import RVService

/// Chris, 22 Dec 2026 13:31Z ("Yes, keep only key files"): agents list and
/// read rv's box folders (VM settings, step logs, disk headers) and the
/// runtime session log, under both stop lists, while box sign-ins, homes,
/// seats, the workspace session log and every write there still stop.
/// Every path and name is made up.
@Suite("rv's box folders read, key files stop (22 Dec)", .timeLimit(.minutes(6)))
struct BoxFolderReadsTests {
    static let box = "~/.config/rv/microvm/projects/0123456789abcdef"

    static func both(_ command: String) async throws -> (lean: Decision, full: Decision) {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let lean = await LeanStopsTests.verdict(command, home: place.lean, cwd: place.cwd)
        let full = await LeanStopsTests.verdict(command, home: place.full, cwd: place.cwd)
        return (lean.result.decision, full.result.decision)
    }

    @Test("reads run under lean and full", arguments: [
        "cat \(box)/vm.json",
        "jq . \(box)/vm.json",
        "head -c 4096 \(box)/project.ext4 | xxd | head",
        "xxd -l 64 \(box)/build.ext4",
        "du -sh ~/.config/rv/microvm/projects/*",
        "ls -la \(box)",
        "tail -5 ~/.config/rv/microvm/steps/0123456789abcdef/.claude~projects~a~b.jsonl",
        "tail -8 ~/.config/rv/runtime-sessions.jsonl",
        "cd ~/.config/rv; tail -8 runtime-sessions.jsonl",
        "ls -la ~/.config/rv/workspaces/app-0123456789abcdef/bin",
        // A week of box work (BoxFolderWeekShapesTests).
        "cd ~/.config/rv/microvm/projects; for d in */; do echo \"== $d\"; ls -la \"$d\" | tail -n +4 | head -12; done | head -90",
        "cd ~/.config/rv/microvm/projects; find . -name 'vm.json' -exec ls -la {} \\; 2>/dev/null",
        "file ~/.config/rv/microvm/rootfs/* 2>/dev/null | cut -c1-200",
        "D=/opt/e2/sbin; cd ~/.config/rv/microvm/projects; for p in 0a1b 2c3d; do echo \"== $p\"; "
            + "$D/dumpe2fs -h $p/project.ext4 2>/dev/null | grep -E \"features:|state\"; "
            + "$D/debugfs -c -R 'ls -l /' $p/project.ext4 2>/dev/null; done",
        "cd ~/.config/rv/microvm/steps/0123abcd; find . -name '*.jsonl' -newer /tmp/mark -exec cat {} \\;",
        "cd ~/.config/rv/microvm/steps/0123abcd; tmux ls",
        "cd ~/.config/rv/microvm/steps/0123abcd; rv box list",
        "sed -n 330,900p ~/.config/rv/microvm/guest/rv-review",
        "cat ~/.config/rv/microvm/ready-stamp 2>/dev/null | head -c 300",
        "for d in ~/.config/rv/workspaces/app*; do echo \"== $(basename $d)\"; ls -la $d | head -20; done",
    ])
    func readsRun(command: String) async throws {
        let verdict = try await Self.both(command)
        #expect(verdict.lean == .allow, "\(command) under lean: \(verdict.lean)")
        #expect(verdict.full == .allow, "\(command) under full: \(verdict.full)")
    }

    /// A step log read through `find -exec cat {} \;` with more after it,
    /// as a week of box work ran it: lean runs it (the full list still
    /// stops it).
    @Test("a find that reads step logs, then more, runs under lean")
    func stepLogFindRunsLean() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let command = "cd ~/.config/rv/microvm/steps/0123abcd; find . -name '*.jsonl' -newer /tmp/mark "
            + "-exec cat {} \\;; tmux ls; rv box list"
        let lean = await LeanStopsTests.verdict(command, home: place.lean, cwd: place.cwd)
        #expect(lean.result.decision == .allow, "\(lean.result.decision)")
    }

    @Test("key files, writes and recursive reads stop under lean and full", arguments: [
        "cat ~/.config/rv/microvm/claude-login/.credentials.json",
        "cat \(box)/home.ext4",
        "cat \(box)/seats.json",
        "cat \(box)/home-stage/ab12/copied/.claude.json",
        "cat ~/.config/rv/workspace-sessions.jsonl",
        "cat ~/.config/rv/mcp.json",
        "grep -r token ~/.config/rv/microvm",
        "find ~/.config/rv/microvm -type f | xargs cat",
        "cp /tmp/x \(box)/vm.json",
        "rm \(box)/vm.json",
        "rm -rf ~/.config/rv/microvm/steps",
        "echo x > ~/.config/rv/runtime-sessions.jsonl",
        "mv \(box)/project.ext4 /tmp/p.ext4",
        "cd ~/.config/rv/microvm/projects; for p in 0a1b 2c3d; do cat $p/home.ext4; done",
        "cd ~/.config/rv/microvm/steps/0123abcd; find ../../claude-login -exec cat {} \\;",
        "for d in ~/.config/rv/workspaces/app*; do ls $d | xargs cat; done",
        "debugfs -R 'dump /etc/passwd /tmp/p' \(box)/project.ext4",
        "sed -i s/a/b/ ~/.config/rv/microvm/guest/rv-review",
        "cp /tmp/x ~/.config/rv/microvm/ready-stamp",
    ])
    func keysStop(command: String) async throws {
        let verdict = try await Self.both(command)
        #expect(verdict.lean != .allow, "\(command) ran under lean")
        #expect(verdict.full != .allow, "\(command) ran under full")
    }
}
