import ArgumentParser
import Foundation
import RVDomain
import RVIPC
import RVPacks
import RVPolicy
import RVService
import Testing
@testable import RVCLI

/// The eight choices of the approved packs page (22 Dec 2026, mockup
/// N6jDhJVBEWzJvKYcPjGEQx), as `rv protect` shows them.
@Suite("rv protect, the eight choices")
struct ProtectChoicesTests {
    private struct Run {
        var out: String
        var err: String
        var exit: Int32
    }

    private static func run(
        _ words: [String], home: HomeDirectory, owner: Bool = false, workspace: String? = nil,
        probe: (@Sendable (String) -> ProtectProbeAnswer)? = nil
    ) async throws -> Run {
        let capture = CLIOutputCapture()
        var exit: Int32 = 0
        try await withCLIProcess(
            home: home, stdinIsTTY: owner, stdoutIsTTY: owner, workspacePath: workspace ?? home.rawValue,
            ownerAuthOutcome: owner ? .authenticated : nil, protectProbe: probe, output: capture
        ) {
            do { try await Protect.parse(words).run() } catch let code as ExitCode { exit = code.rawValue }
        }
        return Run(out: ProtectCommandTests.untimed(capture.stdout), err: ProtectCommandTests.plain(capture.stderr), exit: exit)
    }

    /// Rows of the decision log, an hour old.
    private static func log(_ commands: [String], verdict: String = "allowed", rule: String? = nil, home: HomeDirectory) throws {
        let folder = RVPolicyPaths.configDirectory(home: home).appendingPathComponent("decisions")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let time = format.string(from: Date().addingTimeInterval(-60 * 60))
        let file = folder.appendingPathComponent("\(time.prefix(10)).jsonl")
        var data = (try? Data(contentsOf: file)) ?? Data()
        for command in commands {
            var row = ["command": command, "cwd": "~", "host": "claude", "tool": "Bash", "verdict": verdict, "time": time]
            row["rule"] = rule
            data += try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes]) + Data("\n".utf8)
        }
        try data.write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private static let docker = PackID(unchecked: "containers.docker")

    // 1
    @Test func theListLeadsWithWhatEachStopped() async throws {
        let home = try isolatedHome()
        try Self.log(["git reset --hard", "git reset --hard"], verdict: "denied", rule: "core.git:reset-hard", home: home)
        let out = try await Self.run([], home: home).out
        #expect(out.contains("  ● Git        reset --hard, push --force             2\n"), "\(out)")
        #expect(out.contains("  ● Files      rm -rf outside a project               quiet\n"))
    }

    // 2
    @Test func whatRunsWithAWayBackIsShownApart() async throws {
        let out = try await Self.run(["git"], home: isolatedHome()).out
        #expect(out.contains("  Runs, and rv undo brings it back\n    ↺ git branch -D\n"), "\(out)")
        #expect(out.contains("✕ git branch -D") == false)
    }

    // 3
    @Test func turningOnSaysWhatTheWeekWouldHaveStopped() async throws {
        let home = try isolatedHome()
        try Self.log(["docker system prune -af", "docker ps"], home: home)
        let out = try await Self.run(["docker"], home: home, probe: { command in
            .stopped(rule: RuleID(pack: command.hasPrefix("docker compose") ? PackID(unchecked: "containers.compose") : Self.docker, pattern: "t"))
        }).out
        #expect(out.contains(" 1\n    docker system prune -af"), "\(out)")
        #expect(out.contains("docker ps") == false)
    }

    // 4: no terminal, no question; the one command that says yes.
    @Test func foundOffATerminalChangesNothing() async throws {
        let home = try isolatedHome()
        let bin = URL(fileURLWithPath: home.rawValue).appendingPathComponent("bin")
        for tool in ["docker", "gh"] { try writeExecutableScript(at: bin.appendingPathComponent(tool), source: "#!/bin/sh\n") }
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, environment: ["PATH": bin.path], output: capture) { try await Protect.parse(["found"]).run() }
        #expect(capture.stdout.hasPrefix("◆ rv protect · found · 2 tools on this Mac\n"), "\(capture.stdout)")
        #expect(capture.stdout.contains("  > rv protect "))
        #expect(try PacksFacade.effectiveIDs(home: home).count == 3)
    }

    // 5
    @Test func allowOneCommandInOneProject_andStopItAgain() async throws {
        let home = try isolatedHome()
        let repo = home.rawValue + "/code/shop"
        try FileManager.default.createDirectory(atPath: repo + "/.git", withIntermediateDirectories: true)
        let allow = ["git", "allow", "git reset --hard"]
        let agent = try await Self.run(allow, home: home, workspace: repo)
        #expect(agent.exit == OwnerConfirmation.refusalExitCode)
        #expect(agent.err.hasPrefix("✕ Only you can let a stopped command run. Nothing changed."), "\(agent.err)")

        let owner = try await Self.run(allow, home: home, owner: true, workspace: repo)
        #expect(owner.exit == 0, "\(owner.err)")
        #expect(owner.out.contains("○ git reset --hard runs in shop\n    The rest of Git still stops."), "\(owner.out)")
        let entries = AllowlistStore(baseDirectory: RVPolicyPaths.configDirectory(home: home)).loadUserSnapshot(workspacePath: nil, now: Date()).entries
        #expect(entries.map { $0.repo.map { ($0 as NSString).lastPathComponent } } == ["shop"])
        #expect(try await Self.run(["git"], home: home).out.contains("  Allowed by you\n    ○ git reset --hard"))

        // Stopping it again is anyone's to do.
        let stop = try await Self.run(["git", "stop", "git reset --hard"], home: home, workspace: repo)
        #expect(stop.out.contains("✓ git reset --hard stops again in shop"), "\(stop.out)\(stop.err)")
    }

    @Test func allowNeedsAProject_andNeverAWipe() async throws {
        let home = try isolatedHome()
        let loose = try await Self.run(["git", "allow", "git reset --hard"], home: home, owner: true)
        #expect(loose.exit == 1)
        #expect(loose.err.contains("--everywhere"))
        let wipe = try await Self.run(["files", "allow", "rm -rf ~", "--everywhere"], home: home, owner: true)
        #expect(wipe.exit == 1)
        #expect(wipe.err.contains("Wiping your Mac, your home folder or a disk always stops. Nothing changed."), "\(wipe.err)")
    }

    // 6
    @Test func offForAnHour_comesBackByItself() async throws {
        let home = try isolatedHome()
        _ = try await Self.run(["docker"], home: home)
        let off = try await Self.run(["docker", "off", "1h"], home: home, owner: true)
        #expect(off.exit == 0, "\(off.err)")
        #expect(off.out.contains("off for 1 hour"))
        #expect(off.out.contains("  Then rv turns it back on by itself."), "\(off.out)")
        #expect(try PacksFacade.effectiveIDs(home: home).contains(Self.docker) == false)
        #expect(try PacksFacade.effectiveIDs(home: home, now: Date().addingTimeInterval(60 * 60 + 1)).contains(Self.docker))
        #expect(try await Self.run([], home: home).out.contains("▲ Docker is off until "))
        // Back on now, with nobody asked.
        _ = try await Self.run(["docker", "on"], home: home)
        #expect(try PacksFacade.effectiveIDs(home: home).contains(Self.docker))
    }

    @Test func offWordsParse_andADayIsTheMost() async throws {
        let cases: [(String, ProtectRequest.Lasting?)] = [
            ("1h", .seconds(3600)), ("90m", .seconds(5400)), ("today", .today), ("forever", .untilTurnedOn),
            ("0h", nil), ("-1h", nil), ("soon", nil), ("h", nil), ("1d", nil),
        ]
        for (word, lasting) in cases { #expect(ProtectRequest.Lasting(word) == lasting, "\(word)") }
        let request = try ProtectRequest(words: ["docker", "compose", "off", "1h"])
        #expect(request.tool == "docker compose" && request.off && request.lasting == .seconds(3600))
        let long = try await Self.run(["git", "off", "48h"], home: isolatedHome(), owner: true)
        #expect(long.exit == 1 && long.err.contains("for a day at most"), "\(long.err)")
        // Midnight, never a day later.
        let now = Date()
        let window = try #require(ProtectFlow.window(.today, now: now))
        #expect(window.isOpen(at: now, limit: GuardWindow.packOffLimit))
        #expect(Calendar.current.isDate(window.until.addingTimeInterval(-1), inSameDayAs: now))
    }

    // 7
    @Test func filesOffSaysWhatStillStops() async throws {
        let off = try await Self.run(["files", "off", "1h"], home: isolatedHome(), owner: true)
        #expect(off.out.contains("  Still stopped: wiping your Mac, your home folder or a disk."), "\(off.out)")
    }

    // 8, and the names rv has no pack for
    @Test func noPack_offersTheSentenceForWhatAgentsRan() async throws {
        let home = try isolatedHome()
        try Self.log(["vercel deploy", "vercel env pull", "vercel remove shop"], home: home)
        let run = try await Self.run(["vercel"], home: home)
        #expect(run.exit == 1)
        #expect(run.err == """
          ▲ rv has no Vercel pack yet

          Your agents ran it 3 times this week:
            remove, deploy, env pull

          > rv protect "never run vercel remove"

          A sentence like this works for any command.

        """, "\(run.err)")
    }

    @Test func secretsAreAlwaysProtected() async throws {
        let run = try await Self.run(["secrets"], home: isolatedHome())
        #expect(run.out.contains("● Your keys are always protected"), "\(run.out)")
        #expect(run.out.contains("  > rv protect 1password\n"))
    }

    @Test func tfIsTerraform_andNeverAllowStaysASentence() throws {
        guard case .found(let target) = try ProtectTools.bundled().resolve("tf") else {
            Issue.record("tf names nothing")
            return
        }
        #expect(target.packID.rawValue == "infrastructure.terraform")
        let known: (String) -> Bool = { $0 == "git" }
        #expect(ProtectRequest.OneCommand(words: ["never", "allow", "force", "pushes"], knownTool: known) == nil)
        #expect(ProtectRequest.OneCommand(words: ["git", "allow"], knownTool: known) == nil)
        #expect(ProtectRequest.OneCommand(words: ["git", "stop", "git push -f"], knownTool: known)?.allow == false)
    }

    @Test func why_saysTheToolIsOff_andTurnsItOn() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, output: capture) {
            do { try await Explain.parse(["terraform", "destroy"]).run() } catch let code as ExitCode { #expect(code == .success) }
        }
        #expect(capture.stdout.contains("  ▲ Runs, because Terraform is off\n    it removes ALL managed infrastructure\n\n  > rv protect terraform   turn it on\n"), "\(capture.stdout)")
    }
}
