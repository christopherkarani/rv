import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVTheme
import Testing
@testable import RVCLI

@Suite("rv pi")
struct PiFrontDoorTests {
    @Test func rvPiParsesAndPassesEveryWordThrough() throws {
        let pi = try #require(try RV.parseAsRoot(["pi", "--model", "sonnet", "-p", "fix it"]) as? PiCommand)
        #expect(pi.agentArguments == ["--model", "sonnet", "-p", "fix it"])
        let bare = try #require(try RV.parseAsRoot(["pi"]) as? PiCommand)
        #expect(bare.agentArguments.isEmpty)
        #expect(BoxPlan.target(BoxAgentFrontDoor.boxWords(agent: "pi", arguments: ["--resume"]))
            == .success(.agent("pi", arguments: ["--resume"])))
        #expect(BoxAgentFrontDoor.executableName("pi") == "pi")
        #expect(BoxAgentFrontDoor.arguments("pi", user: ["hello"]) == ["--offline", "hello"])
        #expect(BoxAgentFrontDoor.arguments("pi", user: ["mcp", "list"]) == ["mcp", "list"])
    }

    @Test func aSignInThatStoresNothingFails() throws {
        let home = try isolatedHome()
        let config = URL(fileURLWithPath: home.rawValue).appendingPathComponent(".config/rv", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let secrets = config.appendingPathComponent("secrets.json")
        try Data("{bad".utf8).write(to: secrets)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secrets.path)
        let output = CLIOutputCapture()
        try withCLIProcess(home: home, output: output) {
            #expect(throws: ExitCode(1)) { try LoginConnect.parse(["pi"]).run() }
        }
        #expect(output.stderr.contains("secrets.json"), "\(output.stderr)")
    }

    @Test func helpListsPi() {
        #expect(HelpDispatch.topic(arguments: ["pi", "--help"]) == .agents)
        #expect(HelpDispatch.topic(arguments: ["pi", "--", "--help"]) == nil)
        let page = HelpDispatch.text(.agents, palette: colorOffPalette, all: true)
        #expect(page.contains("rv pi [args...]"))
        #expect(page.contains("rv auth pi login"))
        #expect(CommandVocabulary.Command(rawValue: "pi") == .pi)
    }

    @Test func aPiBoxInTheVMRunsTheImagesPi() {
        let launch = BoxAgentFrontDoor.vmLaunch(wall: .linux, executable: "/usr/bin/env", arguments: ["pi", "--offline"])
        #expect(launch.executable == "/usr/local/bin/pi")
        #expect(launch.arguments == ["--offline"])
    }

    // MARK: Keys

    static let routes = LoginPiSignIn.routes()

    @Test func environmentKeysAreTakenPlaceholdersNever() {
        let found = LoginPiSignIn.fromEnvironment([
            "ANTHROPIC_API_KEY": "sk-ant-api03-" + String(repeating: "a", count: 40),
            "GROQ_API_KEY": "gsk_rvph_" + String(repeating: "b", count: 32),
            "OPENAI_API_KEY": "short",
        ], routes: Self.routes)
        #expect(found.map(\.variable) == ["ANTHROPIC_API_KEY"])
        #expect(found.first?.name == "Anthropic")
    }

    @Test func authFileGivesOnlyAPIKeysNeverSignInsOrCommands() {
        let file = Data("""
            {"anthropic":{"type":"api_key","key":"sk-ant-api03-\(String(repeating: "k", count: 40))"},
             "openai":{"type":"oauth","access":"x","refresh":"y"},
             "groq":{"type":"api_key","key":"!security find-generic-password -ws groq"},
             "google":{"type":"api_key","key":"AIza\(String(repeating: "g", count: 35))"},
             "radius":{"type":"api_key","key":"\(String(repeating: "r", count: 40))"}}
            """.utf8)
        let found = LoginPiSignIn.fromAuthFile(file, routes: Self.routes)
        #expect(found.map(\.variable) == ["ANTHROPIC_API_KEY", "GEMINI_API_KEY"])
        #expect(LoginPiSignIn.fromAuthFile(Data("not json".utf8), routes: Self.routes).isEmpty)
    }

    @Test func thePickerAndTheQuestionReadOneAnswer() {
        let rows = LoginPiSignIn.choices(Self.routes)
        #expect(rows.first?.name == "Anthropic")
        #expect(Set(rows.map(\.variable)).count == rows.count, "one row per key")
        #expect(LoginPiSignIn.choice("2", count: rows.count) == 1)
        #expect(LoginPiSignIn.choice("", count: rows.count) == nil)
        #expect(LoginPiSignIn.choice("99", count: rows.count) == nil)
        #expect(LoginPiSignIn.accepts("") && LoginPiSignIn.accepts("Y") && LoginPiSignIn.accepts("yes"))
        #expect(LoginPiSignIn.accepts("n") == false && LoginPiSignIn.accepts(nil) == false)
    }

    @Test func piKeysConnectByProviderPinnedToItsHost() throws {
        let groq = try #require(LoginProvider.named("groq"))
        #expect(groq.secretName == "GROQ_API_KEY")
        #expect(groq.upstream == "https://api.groq.com")
        let row = try #require(PiProviders.all.first { $0.piID == "groq" })
        #expect(row.allowPaths == ["/openai/v1/**"])
        #expect(groq.allow == row.allow)
        #expect(LoginProvider.named("ANTHROPIC_API_KEY")?.id == "anthropic")
        // OpenAI and Gemini stay with the Codex and agy logins.
        #expect(LoginProvider.named("OPENAI_API_KEY")?.id == "codex")
        #expect(LoginProvider.named("GEMINI_API_KEY")?.id == "agy")
        #expect(LoginProvider.all.contains { $0.id == "groq" } == false, "rv auth stays app and agent logins")
        #expect(LoginAcquire.value(
            provider: groq, home: URL(fileURLWithPath: "/nonexistent"),
            variables: ["GROQ_API_KEY": "gsk_" + String(repeating: "q", count: 40)])?.origin == "imported from $GROQ_API_KEY")
    }

    @Test func aPiProfileStagesEveryPiKeyAndDropsGoneOnes() {
        let managed = BoxAgentProfileWiring.managedSecrets(agent: "pi")
        #expect(managed.isSuperset(of: ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GROQ_API_KEY", "RV_GIT_GITHUB"]))
        let wiring = BoxAgentProfileWiring.plan(
            agent: "pi", wall: .linux, project: "/Users/chris/code/app", policy: RuntimeResourcePolicy(),
            held: ["ANTHROPIC_API_KEY", "GROQ_API_KEY"])
        guard case .create(let profile) = wiring else {
            Issue.record("expected a new profile, got \(wiring)")
            return
        }
        #expect(profile.id == "box-pi")
        #expect(profile.secrets == ["ANTHROPIC_API_KEY", "GROQ_API_KEY"])
        var fewer = profile
        fewer.secrets = ["ANTHROPIC_API_KEY"]
        #expect(BoxAgentProfileWiring.plan(
            agent: "pi", wall: .linux, project: "/Users/chris/code/app",
            policy: RuntimeResourcePolicy(profiles: [profile]), held: ["ANTHROPIC_API_KEY"]) == .replace(fewer))
    }

    @Test func linesAreInkPlainWhenColourIsOff() {
        let stored = PiLines.stored(["Anthropic", "Groq"], origin: "your environment", seconds: 0.2, palette: colorOffPalette)
        #expect(stored == "✓ Pi keys  Anthropic, Groq · from your environment  [0.2s]\n")
        #expect(PiLines.noKey(palette: colorOffPalette).hasSuffix("  > rv auth pi login\n"))
    }
}
