import Foundation
import Testing
@testable import RVIsolation
@testable import RVSecrets

@Suite("Project key lists")
struct ProjectKeysTests {
    private static func key(_ name: String, _ account: String, env: String) -> SecretDefinition {
        SecretDefinition(
            name: name, source: .keychain(service: "rv", account: account),
            delivery: .gateway(SecretGatewayBinding(upstream: URL(string: "https://api.stripe.com")!, baseURLEnv: env)))
    }

    @Test func theLiveValueGoesBehindThePlainNameOnlyWhereAllowed() {
        let kept = SecretsConfiguration(secrets: [
            Self.key("STRIPE_SECRET_KEY", "test", env: "A_URL"), Self.key("STRIPE_SECRET_KEY__live", "live", env: "B_URL"),
        ])
        #expect(kept.usingLive([]) == kept)
        let live = kept.usingLive(["STRIPE_SECRET_KEY"])
        #expect(live.secret(named: "STRIPE_SECRET_KEY")?.source == .keychain(service: "rv", account: "live"))
        #expect(live.secret(named: "STRIPE_SECRET_KEY")?.delivery == kept.secrets[0].delivery, "its own rules stay")
        #expect(kept.usingLive(["RESEND_API_KEY"]) == kept)
    }

    @Test func aFileThatCannotBeReadAllowsNoLiveKey() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rv-pk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        #expect(KeyProjects.update(directory) { projects in
            projects.projects["/shop", default: .init(seen: Date())].live = ["STRIPE_SECRET_KEY"]
        })
        #expect(KeyProjects.live(in: "/shop", directory) == ["STRIPE_SECRET_KEY"])
        #expect(KeyProjects.live(in: "/landing", directory) == [])
        try Data("not json".utf8).write(to: directory.appendingPathComponent(KeyProjects.file))
        #expect(KeyProjects.live(in: "/shop", directory) == [])
    }
}

@Suite("Calling agent process")
struct CallingAgentProcessTests {
    private func above(_ chain: [Int32: (Int32?, [String])], from pid: Int32 = 9) -> Bool {
        CallingAgentProcess.isAbove(pid, parent: { chain[$0]?.0 }, program: { chain[$0]?.1 ?? [] })
    }

    @Test func aPersonsShellHasNoAgentAbove() {
        #expect(above([9: (8, []), 8: (7, ["/bin/zsh"]), 7: (6, ["/usr/bin/login"]), 6: (1, ["/Applications/Ghostty.app/Contents/MacOS/ghostty"])]) == false)
    }

    @Test(arguments: [
        "/Users/x/.local/share/claude/versions/2.1.354", "/opt/homebrew/bin/codex", "/usr/local/bin/opencode",
        "/usr/lib/node_modules/@anthropic-ai/claude-code/cli.js", "/home/x/.local/bin/claude (deleted)",
    ])
    func anAgentAboveIsSeenWhateverTheEnvironmentSays(program: String) {
        #expect(above([9: (8, []), 8: (7, ["/bin/bash"]), 7: (1, [program])]))
    }

    @Test func aFolderNamedForAnAgentIsNotOne() {
        #expect(above([9: (8, []), 8: (1, ["/Users/claude/bin/fish"])]) == false)
        #expect(above([9: (8, []), 8: (1, ["/Users/x/codex/run"])]) == false)
    }

    @Test func aWayUpThatCannotBeReadCountsAsAnAgent() {
        #expect(above([9: (8, []), 8: (nil, ["/bin/zsh"])]))
    }

    @Test func anInterpretersScriptIsItsProgram() {
        #expect(CallingAgentProcess.script("/usr/bin/node", arguments: ["node", "--no-warnings", "/x/@openai/codex/bin/codex.js"])
            == ["/x/@openai/codex/bin/codex.js"])
        #expect(CallingAgentProcess.script("/bin/zsh", arguments: ["zsh", "codex"]) == [])
    }

    @Test func thisProcessCanReadItsOwnParent() {
        #expect(CallingAgentProcess.parent(of: getpid()) == getppid())
        #expect(CallingAgentProcess.program(of: getppid()).isEmpty == false)
    }
}
