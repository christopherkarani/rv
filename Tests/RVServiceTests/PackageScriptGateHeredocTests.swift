import Foundation
import Testing
@testable import RVService
import RVDomain

/// A data heredoc's body is a file's text, not commands: the script gate
/// must not read its lines as runners. Shapes from real sessions, with
/// made-up names: a Python helper written with `cat > … <<'E'` whose lines
/// name `node_modules` paths read as hidden runners, so the gate called
/// the whole command unresolved and the lean route stopped it as "rv could
/// not finish" (22 Dec 2026, build 29).
@Suite("Package script gate: heredoc bodies")
struct PackageScriptGateHeredocTests {
    typealias Forms = PackageScriptGateFormsTests

    /// A helper written to a file, then run: 3 data lines that name
    /// globally installed packages' files, then the run.
    static let helperWrite = """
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

    @Test("a helper's text written through a data heredoc names no runner")
    func dataHeredocBodyIsNotRead() throws {
        let plain = try Forms.makeDir(["test": "vitest run"])
        defer { try? FileManager.default.removeItem(at: plain) }
        #expect(Forms.isClear(Forms.evaluate(Self.helperWrite, cwd: plain)))
        #expect(Forms.isClear(Forms.evaluate("tee notes.md <<'E'\nnpm test\nE", cwd: plain)))
    }

    @Test("a body a shell reads is still read", arguments: [
        "bash <<'E'\nnpm test\nE",
        "sh <<E\nnpm test\nE",
        "cat <<'E' | sh\nnpm test\nE",
    ])
    func shellHeredocBodyIsRead(command: String) throws {
        let poisoned = try Forms.makeDir(["test": Forms.poison])
        defer { try? FileManager.default.removeItem(at: poisoned) }
        #expect(Forms.isDeny(Forms.evaluate(command, cwd: poisoned)), "\(command)")
    }

    @Test("a manifest written through a heredoc before a runner stays unresolved")
    func manifestWrittenFirstStaysUnresolved() throws {
        let plain = try Forms.makeDir(["test": "vitest run"])
        defer { try? FileManager.default.removeItem(at: plain) }
        let command = "cat > package.json <<'E'\n{\"scripts\":{\"test\":\"vitest run\"}}\nE\nnpm test"
        #expect(Forms.isUnresolved(Forms.evaluate(command, cwd: plain)))
    }

    /// `npm init` may write the manifest `npm install` then reads: rv can't
    /// tell which lifecycle scripts run, honestly.
    @Test("an install after a manifest the command may create stays unresolved")
    func installAfterInitStaysUnresolved() throws {
        let place = try Forms.emptyDir()
        defer { try? FileManager.default.removeItem(at: place) }
        let command = "cd \(place.path) && [ -L node_modules ] && rm node_modules && "
            + "{ [ -f package.json ] || npm init -y >/dev/null; } && npm install @acme/lib@1.2.3 2>&1 | tail -15; "
            + "ls -ld node_modules; ls node_modules/@acme"
        #expect(Forms.isUnresolved(Forms.evaluate(command, cwd: place)))
    }
}
