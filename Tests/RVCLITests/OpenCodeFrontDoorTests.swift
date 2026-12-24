import Foundation
import RVDomain
import RVIsolation
import RVTheme
import Testing
@testable import RVCLI
@testable import RVSecrets
import ArgumentParser
import RVMCP

@Suite("rv opencode")
struct OpenCodeFrontDoorTests {
    @Test func opencodeIsAFrontDoorAgent() throws {
        let command = try #require(try RV.parseAsRoot(["opencode", "run", "fix it"]) as? OpenCode)
        #expect(command.agentArguments == ["run", "fix it"])
        #expect(BoxAgentFrontDoor.executableName("open-code") == "opencode")
        #expect(BoxAgentFrontDoor.executableName("opencode") == "opencode")
        #expect(BoxAgentFrontDoor.hook("open-code") == .opencode)
        #expect(BoxAgentFrontDoor.arguments("opencode", user: []) == ["--auto"])
        #expect(BoxAgentFrontDoor.arguments("opencode", user: ["run", "fix it"]) == ["run", "--auto", "fix it"])
        #expect(BoxAgentFrontDoor.arguments("opencode", user: ["--yolo"]) == ["--yolo"])
        #expect(BoxAgentFrontDoor.boxWords(agent: "opencode", arguments: ["-c"]) == ["opencode", "--", "-c"])
    }

    @Test func theLinuxBoxRunsTheImagesOpenCode() {
        let vm = BoxAgentFrontDoor.vmLaunch(wall: .linux, executable: "/usr/bin/env", arguments: ["opencode", "--auto"])
        #expect(vm.executable == "/usr/local/bin/opencode")
        #expect(vm.arguments == ["--auto"])
        #expect(vm.options?.image == BoxAgentImage.current.reference)
    }

    @Test func aProfileRvMadeManagesEveryOpenCodeKey() {
        let managed = BoxAgentProfileWiring.managedSecrets(agent: "opencode")
        #expect(managed.isSuperset(of: ["ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GEMINI_API_KEY", "OPENROUTER_API_KEY"]))
        #expect(managed.contains(BoxGitAccess.secretName))
    }

    @Test func aPastedKeyGoesToItsProvider() {
        #expect(LoginProvider.openCodeKey(Data("sk-ant-api03-abc".utf8))?.secretName == "ANTHROPIC_API_KEY")
        #expect(LoginProvider.openCodeKey(Data("sk-proj-abc".utf8))?.secretName == "OPENAI_API_KEY")
        let anthropic = LoginProvider.named("anthropic")
        #expect(anthropic?.upstream == "https://api.anthropic.com")
        #expect(anthropic?.placeholderPrefix == "sk-ant-")
        #expect(LoginProvider.agentLogin(.opencode) == nil)
    }

    @Test func theFirstRunOffersAKeyOnlyWhenNoneIsHeld() throws {
        let fixture = try SecretsCLIFixture()
        defer { fixture.tearDown() }
        let environment = fixture.environment()
        let empty = try SecretsRun.configuration(environment).get()
        #expect(LoginFirstRun.offer(agentName: "opencode", executable: "opencode", configuration: empty, atTerminal: true) == .opencode)
        #expect(LoginFirstRun.offer(agentName: "opencode", executable: "opencode", configuration: empty, atTerminal: false) == nil)
        _ = try LoginRun.connect(
            provider: "anthropic", value: Data(("sk-ant-" + String(repeating: "a", count: 40)).utf8), origin: "pasted",
            environment: environment).get()
        let held = try SecretsRun.configuration(environment).get()
        #expect(LoginFirstRun.offer(agentName: "opencode", executable: "opencode", configuration: held, atTerminal: true) == nil)
        guard case .gateway(let binding)? = held.secret(named: "ANTHROPIC_API_KEY")?.delivery else {
            Issue.record("the Anthropic key is not gateway-delivered")
            return
        }
        #expect(binding.upstream.host == "api.anthropic.com")
        #expect(BoxAgentHeldLogin.held(.opencode, configuration: held, codexAccount: nil)?.secretNames == ["ANTHROPIC_API_KEY"])
    }

    @Test func aProjectThatTurnsRvsPluginOffGetsOneGreyLine() {
        let files = [
            "/p/opencode.json": Data(#"{"plugins": ["-rv"]}"#.utf8),
            "/p/.opencode/opencode.jsonc": Data("{ // all off\n \"plugins\": [\"-*\"] }".utf8),
        ]
        let plain = BoxInk.palette(isTerminal: false, environment: [:])
        let line = OpenCodeBoxLines.pluginOffLine(project: "/p", palette: plain, read: { files[$0] })
        #expect(line == "  rv's plugin is off in this project (opencode.json, .opencode/opencode.jsonc) · the box still holds\n")
        #expect(OpenCodeBoxLines.pluginOffLine(project: "/q", palette: plain, read: { files[$0] }) == nil)
        let colour = BoxInk.palette(isTerminal: true, environment: ["TERM": "xterm-256color"])
        if colour.colorsEnabled {
            #expect(OpenCodeBoxLines.pluginOffLine(project: "/p", palette: colour, read: { files[$0] })?
                .hasPrefix("  \(colour.silver)") == true)
        }
    }

    @Test func mcpPickupReadsOpenCodesUserConfig() {
        #expect(BoxMCPPickup.Source.of(.opencode)?.host == .opencode)
        #expect(BoxMCPPickup.Source.of(.opencode)?.name == "OpenCode")
    }
}
