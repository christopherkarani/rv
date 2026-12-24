#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVPresentation
import RVService
import Testing
@testable import RVCLI

/// Running the agents' own programs: found the way the person's shell finds
/// them, offline, from `/`, and never before a copy of the settings they
/// are about to rewrite.
@Suite("Agent programs")
struct AgentPluginTests {
    /// A HOME with stand-ins for `hermes` and `openclaw` on PATH that write
    /// what they were asked, and where from, to `calls`.
    private func withPrograms(_ body: (OwnedPaths, [String: String]) throws -> Void) throws {
        try withTempHome { home, layout, _ in
            let bin = home.appendingPathComponent("programs", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            for name in ["hermes", "openclaw"] {
                try makeExecutable(bin.appendingPathComponent(name), contents: """
                    #!/bin/sh
                    echo "\(name) $* from $(pwd) by $HTTPS_PROXY $https_proxy [$NO_PROXY]" >> "$HOME/calls"

                    """)
            }
            try body(layout, ["HOME": home.path, "PATH": bin.path + ":/usr/bin:/bin", "NO_PROXY": "example.com"])
        }
    }

    private func plugin(_ layout: OwnedPaths, _ environment: [String: String]) -> AgentPlugin {
        AgentPlugin(environment: environment, layout: layout, files: FileOps(fileManager: .default))
    }

    private func calls(_ layout: OwnedPaths) -> [String] {
        ((try? String(contentsOfFile: layout.home.rawValue + "/calls", encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init).sorted()
    }

    private func write(_ text: String, to path: String) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    private func copies(of path: String) throws -> [String] {
        let folder = (path as NSString).deletingLastPathComponent
        return try FileManager.default.contentsOfDirectory(atPath: folder)
            .filter { $0.hasPrefix((path as NSString).lastPathComponent + ".rv-backup-") }
            .map { try String(contentsOfFile: folder + "/" + $0, encoding: .utf8) }
    }

    private static let nowhere = "from / by http://127.0.0.1:9 http://127.0.0.1:9 []"

    @Test func turningOnRunsTheAgentsOwnCommandAfterACopy() throws {
        try withPrograms { layout, environment in
            try write("# mine\nmodel: x\n", to: layout.hermesConfig)
            plugin(layout, environment).turnOn([.hermes, .openclaw, .codex, .claude])
            #expect(calls(layout) == [
                "hermes plugins enable rv-guard --no-allow-tool-override \(Self.nowhere)",
                "openclaw plugins enable rv-guard \(Self.nowhere)",
            ])
            #expect(try copies(of: layout.hermesConfig) == ["# mine\nmodel: x\n"])
        }
    }

    /// No copy, no change: the agent's command would drop the comments.
    @Test(.enabled(if: getuid() != 0, "root writes anywhere"))
    func aFileThatCantBeCopiedIsLeftAlone() throws {
        try withPrograms { layout, environment in
            try write("# mine\n", to: layout.hermesConfig)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: layout.hermesDirectory)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: layout.hermesDirectory) }
            plugin(layout, environment).turnOn([.hermes])
            #expect(calls(layout).isEmpty)
        }
    }

    @Test func takingItOutOfTheSettings() throws {
        try withPrograms { layout, environment in
            let plugin = plugin(layout, environment)
            // Nothing of rv's in there, or no file: nothing to run.
            plugin.forget([.openclaw, .hermes, .codex])
            try write("{ plugins: { entries: { mine: { enabled: true } } } }", to: layout.openClawConfig)
            plugin.forget([.openclaw])
            #expect(calls(layout).isEmpty)
            try write("{ plugins: { entries: { 'rv-guard': { enabled: true } } } }", to: layout.openClawConfig)
            plugin.forget([.hermes, .codex])
            #expect(calls(layout).isEmpty)
            plugin.forget([.openclaw])
            #expect(calls(layout) == ["openclaw config unset plugins.entries.rv-guard \(Self.nowhere)"])
            #expect(try copies(of: layout.openClawConfig).count == 1)
        }
    }

    @Test func noProgramIsNothingToRun() throws {
        try withPrograms { layout, _ in
            try write("model: x\n", to: layout.hermesConfig)
            plugin(layout, ["HOME": layout.home.rawValue, "PATH": "/usr/bin:/bin"]).turnOn([.hermes])
            #expect(calls(layout).isEmpty)
            #expect(try copies(of: layout.hermesConfig).isEmpty)
        }
    }

    // MARK: - Finding a program

    @Test func aProgramIsFoundOnPathThenWhereAgentsInstall() throws {
        try withTempHome { home, _, _ in
            let path = home.appendingPathComponent("on-path"), own = home.appendingPathComponent(".local/bin")
            for folder in [path, own] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try makeExecutable(folder.appendingPathComponent("claude"))
            }
            func find(_ name: String, path: String) -> String? {
                AgentProgram.find(name, home: home.path, environment: ["PATH": path])
            }
            #expect(find("claude", path: "/usr/bin:\(path.path)") == path.path + "/claude")
            #expect(find("claude", path: "/usr/bin:/bin") == own.path + "/claude")
            // A relative entry would name a file in the current folder.
            #expect(find("claude", path: "on-path:.") == own.path + "/claude")
            #expect(find("no-such-agent", path: path.path) == nil)
            // Not runnable is not found.
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o644], ofItemAtPath: path.path + "/claude")
            #expect(find("claude", path: path.path) == own.path + "/claude")
        }
    }

    // MARK: - The live wiring

    /// A stand-in `claude` that reports a broken settings file: the live
    /// reader runs it, reads its answer and names the file.
    @Test func theLiveReaderRunsTheProgramAndReadsItsReport() throws {
        try withTempHome { home, layout, _ in
            let bin = home.appendingPathComponent("programs", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try makeExecutable(bin.appendingPathComponent("claude"), contents: """
                #!/bin/sh
                [ "$1" = doctor ] || exit 1
                printf 'Claude Code doctor\\n\\nInvalid settings\\n- %s: Invalid or malformed JSON\\n\\nUpdates\\n' "$HOME/.claude/settings.json"

                """)
            try write("{}", to: layout.claudeSettings)
            let agents = AgentHookUse.live(
                home: layout.home, environment: ["HOME": home.path, "PATH": bin.path + ":/usr/bin:/bin"])
            #expect(agents.uses(of: [.claude, .grok]) == [
                .claude: .off(.refused(file: "~/.claude/settings.json", why: "Invalid or malformed JSON")), .grok: .cannotAsk,
            ])
        }
    }
}
