import Testing
import RVDomain
@testable import RVEngine

/// "Packs are the stop list" (Chris, 21 Dec 2026): the engine side of the
/// pack fixes, each proved both ways. Whole-pack rows live in the corpus
/// (`deny.stoplist.*`, `near.stoplist.*`, `mcp.allow.stoplist.*`).
@Suite("Stop list pack fixes")
struct StopListPackFixesTests {
    // MARK: Fix 1: reads of rv's config folder

    @Test("a file rv's config folder holds no key in reads", arguments: [
        "~/.config/rv/config.json", "$HOME/.config/rv/policy.toml", "/Users/u/.config/rv/hook-misses.jsonl",
        "~/.config/rv/decisions/2026-12-21.jsonl", "~/.config/rv/decisions/*.jsonl", "~/.config/rv/packs/acme.json",
        "/home/u/.config/rv/models", "~/.config/rv/microvm/kernel/vmlinux",
    ])
    func readableConfig(path: String) {
        #expect(SecretPathGuard.isReadableRVLog(path), "\(path)")
    }

    @Test("a key, token or login there stays unread", arguments: [
        "~/.config/rv/seats.json", "~/.config/rv/Seats.json", "~/.config/rv/workspace-sessions.jsonl",
        "~/.config/rv/secrets.json", "~/.config/rv/mcp.json", "~/.config/rv/audit.key", "~/.config/rv/approvals.key",
        "~/.config/rv/.policy-revisions.key", "~/.config/rv/secrets-oauth/github.json", "~/.config/rv/mcp-oauth/x.json",
        "~/.config/rv/logins/codex", "~/.config/rv/microvm/claude-login", "~/.config/rv/boxes/b1/home/.claude.json",
        "~/.config/rv/workspaces/w1/home/x", "~/.config/rv/undo/1/.env", "~/.config/rv/org-key.private",
        "~/.config/rv/console.json", "~/.config/rv/x-token.json", "~/.config/rv/*.json", "~/.config/rv/./seats.json",
        "~/.config/rv/decisions/../seats.json", "~/.config/rv/", "~/.config/rv/$X", "/tmp/.config/rv/config.json",
    ])
    func tokenHolding(path: String) {
        #expect(SecretPathGuard.isReadableRVLog(path) == false, "\(path)")
    }

    @Test func fileDoorReadsRunWritesStop() {
        let config = FileToolPath(rawValue: "/Users/u/.config/rv/config.json")
        #expect(evaluateFileTool(FileToolAction(kind: .read, path: config)).decision == .allow)
        for kind in [FileToolKind.edit, .write] {
            guard case .deny(let deny) = evaluateFileTool(FileToolAction(kind: kind, path: config)).decision else {
                Issue.record("\(kind) of rv's config must stop")
                continue
            }
            #expect(deny.ruleID.rawValue == "core.secrets:home-rv-config")
        }
        let seats = FileToolPath(rawValue: "/Users/u/.config/rv/seats.json")
        #expect(evaluateFileTool(FileToolAction(kind: .read, path: seats)).decision != .allow)
    }

    // MARK: Fix 5b: the caller's own terminal

    @Test func callerTerminalIsExact() {
        for sink in ["/dev/tty", "/dev/ttys014", "/dev/pts/3"] {
            #expect(isCallerTerminal(sink), "\(sink)")
            #expect(isDiscardSink(sink), "\(sink)")
        }
        for device in ["/dev/sda", "/dev/disk0", "/dev/ttyS0", "/dev/ttys", "/dev/pts/", "/dev/pts/3/x", "/dev/tty/x",
                       "/dev/ttys01a", "/tmp/dev/tty"] {
            #expect(isCallerTerminal(device) == false, "\(device)")
        }
    }

    // MARK: Stop list: stopping rvd by hand

    @Test("stopping rvd by hand is a deny with rv's rule", arguments: [
        "launchctl bootout gui/501/dev.rv.rvd", "launchctl unload ~/Library/LaunchAgents/dev.rv.rvd.plist",
        "launchctl remove dev.rv.rvd", "launchctl kill 9 gui/501/dev.rv.rvd", "pkill rvd", "killall rvd",
        "kill $(pgrep rvd)", "rv why x; pkill rvd", "launchctl unload /tmp/x.plist",
    ])
    func rvdStop(command: String) {
        let result = RVDStopGuard.deny(ShellCommand(rawValue: command), matchingView: Normalize.matchingView(of: ShellCommand(rawValue: command)))
        guard case .deny(let deny)? = result?.decision else {
            Issue.record("\(command) must deny")
            return
        }
        #expect(deny.ruleID == RVDStopGuard.ruleID)
        #expect(deny.ruleID.rawValue == "core.secrets:rvd-stop")
    }

    @Test("other lifecycle commands, and rv's own readers, are not a stop", arguments: [
        "launchctl list", "launchctl bootout gui/501/com.example.agent",
        "launchctl unload ~/Library/LaunchAgents/com.example.agent.plist",
        "launchctl unload /Library/LaunchDaemons/com.example.daemon.plist", "pkill node", "kill 1234", "pgrep rvd",
        "rv why 'pkill rvd'", "rv test 'launchctl bootout gui/501/dev.rv.rvd'",
        // A program rv cannot name is the service's to judge (`HostStopList`).
        "$X bootout gui/501/dev.rv.rvd",
    ])
    func notRVDStop(command: String) {
        let shell = ShellCommand(rawValue: command)
        #expect(RVDStopGuard.deny(shell, matchingView: Normalize.matchingView(of: shell)) == nil, "\(command)")
    }

    @Test func aPlistOutsideTheAgentFoldersStaysOpaque() {
        #expect(RVDStopGuard.stopsRVD("launchctl unload /tmp/com.example.agent.plist"))
        #expect(RVDStopGuard.stopsRVD("launchctl unload ~/Library/LaunchAgents/../x.plist"))
        #expect(RVDStopGuard.stopsRVD("launchctl unload ~/Library/LaunchAgents/*.plist"))
        #expect(RVDStopGuard.stopsRVD("launchctl unload ~/Library/LaunchAgents/com.example.agent.plist") == false)
    }
}
