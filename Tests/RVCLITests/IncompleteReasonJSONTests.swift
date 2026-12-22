import Foundation
import Testing
import RVDomain
import RVPolicy
import RVTheme
@testable import RVCLI

/// `rv test --json` and `rv why --json` for shapes agents sent on 22 Dec
/// 2026 that came back as an unexplained "rv could not finish": each
/// unfinished check names itself, and a helper written through a data
/// heredoc is read again. Every name and path is made up.
@Suite("rv test / rv why: an unfinished check says which")
struct IncompleteReasonJSONTests {
    private static let robotProbe = ThemeProbe(
        stdinIsTTY: false, stdoutIsTTY: false, jsonFlag: true, robotFlag: true,
        plainFlag: false, noColorFlag: false, ci: false, noColorEnv: false, termDumb: false
    )

    private static func json(_ kind: CLIKind, _ command: String, cwd: String) async throws -> [String: Any] {
        let home = try isolatedHome()
        defer { try? FileManager.default.removeItem(atPath: home.rawValue) }
        let run = try await CommandRun.run(
            kind: kind, command: command, probe: robotProbe, requested: .robot, cwd: cwd,
            allowOnceDirectory: try isolatedAllowOnceDirectory(), home: home
        )
        return try #require(JSONSerialization.jsonObject(with: Data(run.stdout.utf8)) as? [String: Any])
    }

    private static func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-incomplete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 7 separators, 3 pipes, a `{ …; }` group with a nested `||`: an
    /// install after `rm node_modules` in a folder that is no repository.
    /// `npm install` may read a manifest the command writes first, so rv
    /// can't tell which lifecycle scripts run; the `rm` is the first thing
    /// rv reports (`builtin.action:unresolved-path`). Since package scripts rv can't
    /// see run on the host's stop list (Chris, 22 Dec 2026, "Run it and
    /// log it"), the unfinished script check no longer stops the command
    /// first, so the report names the `rm`; both run and are logged.
    @Test("an install after an rm outside a repo reports the rm", arguments: [CLIKind.test, .explain])
    func installAfterRemoveNamesTheRemove(kind: CLIKind) async throws {
        let place = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: place) }
        let command = "cd \(place.path) && [ -L node_modules ] && rm node_modules && "
            + "{ [ -f package.json ] || npm init -y >/dev/null; } && npm install @acme/lib@1.2.3 2>&1 | tail -15; "
            + "ls -ld node_modules; ls node_modules/@acme"
        let object = try await Self.json(kind, command, cwd: place.path)
        #expect(object["decision"] as? String == "deny", "\(object)")
        #expect(object["rule_id"] as? String == "builtin.action:unresolved-path", "\(object)")
        // Each unfinished reason's code and sentence: RobotPayloadTests.
    }

    /// 12 lines: a helper whose text names globally installed packages'
    /// files, written with `cat > … <<'E'`, then run.
    @Test("a helper written through a data heredoc is not an unfinished check", arguments: [CLIKind.test, .explain])
    func helperWriteDecides(kind: CLIKind) async throws {
        let place = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: place) }
        let command = """
            R=~/work/runs
            cat > ~/work/probe/scan.py <<'E'
            import re,os,glob
            P='/usr/local/lib/node_modules/@acme/tool'
            for f in sorted(glob.glob(P+'/dist/**/*.js',recursive=True)):
                L=open(f).read().split('\\n'); hit=[i for i,l in enumerate(L) if re.search(r'spawn|process\\.env',l)]
            def scan(path,pats):
                print('##',path,len(pats))
            scan('/usr/local/lib/node_modules/@acme/cli/bin/acme.exe',[rb'new StdioTransport\\(',rb'StdioTransport\\('])
            scan('/usr/local/lib/node_modules/@other/app/bin/app.exe',[rb'"LOGNAME","PATH"',rb'APP_MCP_[A-Z_]+'])
            E
            cd ~/work/probe; python3 $R/drive.py run --cols 170 -- tool start
            """
        let object = try await Self.json(kind, command, cwd: place.path)
        #expect(object["decision"] as? String != "indeterminate", "\(object)")
        #expect(object["reason_code"] == nil, "\(object)")
    }
}
