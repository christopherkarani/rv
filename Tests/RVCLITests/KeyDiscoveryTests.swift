import Foundation
import RVIsolation
import Testing
@testable import RVCLI
import RVDomain

/// The keys step's pure core: what the scan finds in shell files, the
/// environment and tool logins, what the plan offers, and the words. Every
/// value here is fake.
@Suite("Key discovery")
struct KeyDiscoveryTests {
    static let names = KnownSecretDefaults.names
    static let fakeOpenAI = "sk-fake-openai-0000aaaa1111"
    static let fakeGitHub = "ghp_fakeGitHubToken0000bbbb"

    @Test func exports_readsThePlainForms() {
        let file = """
            # export OPENAI_API_KEY=commented-out-0000
            export OPENAI_API_KEY=\(Self.fakeOpenAI)
              export ANTHROPIC_API_KEY="sk-ant-fake-0000cccc" # work
            export STRIPE_SECRET_KEY='sk_test_fake0000dddd';
            OPENAI_BASE_URL=https://example.invalid
            exported GITHUB_TOKEN=not-an-export-0000
            """
        #expect(KeyScan.exports(in: file) == [
            KeyScan.Export(name: "OPENAI_API_KEY", line: 2, literal: Self.fakeOpenAI),
            KeyScan.Export(name: "ANTHROPIC_API_KEY", line: 3, literal: "sk-ant-fake-0000cccc"),
            KeyScan.Export(name: "STRIPE_SECRET_KEY", line: 4, literal: "sk_test_fake0000dddd"),
        ])
    }

    @Test("a value the shell builds is a sighting with no value", arguments: [
        "export OPENAI_API_KEY=$(op read op://dev/openai)",
        "export OPENAI_API_KEY=\"$OPENAI_FROM_VAULT\"",
        "export OPENAI_API_KEY=`cat ~/.openai`",
        "export OPENAI_API_KEY=short",
    ])
    func exports_dynamicValueHasNoLiteral(line: String) {
        #expect(KeyScan.exports(in: line) == [KeyScan.Export(name: "OPENAI_API_KEY", line: 1, literal: nil)])
    }

    @Test("lines that are not one plain export are skipped", arguments: [
        "export OPENAI_API_KEY=\"unclosed",
        "export OPENAI_API_KEY=sk-fake-0000 && echo hi",
        "export 1BAD=sk-fake-0000aaaa",
        "exportOPENAI_API_KEY=sk-fake-0000aaaa",
    ])
    func exports_skipsWhatItCannotRead(line: String) {
        #expect(KeyScan.exports(in: line).isEmpty)
    }

    @Test func find_namesEveryPlace_andPrefersTheFilesValue() {
        let input = KeyScanInput(
            shellFiles: [
                ShellStartupFile(displayPath: "~/.zshrc", contents: "export OPENAI_API_KEY=sk-fake-from-file-0000\n"),
                ShellStartupFile(displayPath: "~/.bashrc", contents: "export UNRELATED_TOKEN=fake-0000aaaa\n"),
            ],
            environment: ["OPENAI_API_KEY": Self.fakeOpenAI, "PATH": "/usr/bin"],
            ghHosts: "github.com:\n    user: someone\n    oauth_token: \(Self.fakeGitHub)\n")
        let found = KeyScan.find(input, names: Self.names)
        #expect(found.map(\.name) == ["OPENAI_API_KEY", "GITHUB_TOKEN"])
        #expect(found[0].sightings == [.shellFile(path: "~/.zshrc", line: 1), .environment])
        #expect(found[0].value == FoundKeyValue("sk-fake-from-file-0000"))
        #expect(found[0].valueSighting == .shellFile(path: "~/.zshrc", line: 1))
        #expect(found[0].environmentDiffers)
        #expect(found[1].sightings == [.login("gh")])
        #expect(found[1].valueSighting == .login("gh"))
        #expect(found[1].value == FoundKeyValue(Self.fakeGitHub))
    }

    /// Review blocker 1: an agent that starts rv with its own environment
    /// must not get its value kept under the shell file's name.
    @Test func plan_neverOffersAKeyWhoseFileAndEnvironmentDisagree() throws {
        let file = ShellStartupFile(displayPath: "~/.zshrc", contents: "export OPENAI_API_KEY=sk-fake-from-file-0000\n")
        let planted = KeyScan.find(
            KeyScanInput(shellFiles: [file], environment: ["OPENAI_API_KEY": "sk-fake-planted-0000"]), names: Self.names)
        let plan = KeyPlan.make(planted, kept: [])
        #expect(plan.offers.isEmpty)
        #expect(plan.conflicts.map(\.name) == ["OPENAI_API_KEY"])
        #expect(KeysScreen.conflictLines(plan.conflicts)
            == "◐ OPENAI_API_KEY in ~/.zshrc:1 differs from the environment's · kept neither · rv secrets add OPENAI_API_KEY\n")

        let agreeing = KeyScan.find(
            KeyScanInput(shellFiles: [file], environment: ["OPENAI_API_KEY": "sk-fake-from-file-0000"]), names: Self.names)
        let offer = try #require(KeyPlan.make(agreeing, kept: []).offers.first)
        #expect(offer.source == .shellFile(path: "~/.zshrc", line: 1))

        let environmentOnly = KeyScan.find(KeyScanInput(environment: ["OPENAI_API_KEY": Self.fakeOpenAI]), names: Self.names)
        let fromEnvironment = try #require(KeyPlan.make(environmentOnly, kept: []).offers.first)
        #expect(fromEnvironment.source == .environment)
        #expect(KeysScreen.found([fromEnvironment]) == "◆ rv found 1 key · OPENAI_API_KEY in the environment\n")
    }

    @Test func find_takesTheLastLiteralLineInAFile() {
        let input = KeyScanInput(shellFiles: [ShellStartupFile(
            displayPath: "~/.zshrc",
            contents: "export OPENAI_API_KEY=sk-fake-old-0000\nexport OPENAI_API_KEY=sk-fake-new-0000\n")])
        let found = KeyScan.find(input, names: Self.names)
        #expect(found.first?.sightings.count == 2)
        #expect(found.first?.value == FoundKeyValue("sk-fake-new-0000"))
    }

    @Test func find_skipsStandIns_andTokenFreeLogins() {
        let input = KeyScanInput(
            environment: ["OPENAI_API_KEY": "sk-rvph_3f9a00000000", "GITHUB_TOKEN": ""],
            ghHosts: "github.com:\n    user: someone\n    git_protocol: https\n",
            vercelAuth: Data(#"{"token": ""}"#.utf8))
        #expect(KeyScan.find(input, names: Self.names).isEmpty)
    }

    /// Review blocker 2: in a multi-account `hosts.yml` only the active
    /// account's token (directly under `github.com:`) is read.
    @Test func ghToken_ignoresNestedAccountTokens() {
        let multi = """
            github.com:
                users:
                    old-account:
                        oauth_token: ghp_fakeInactive00000000
                    someone:
                        oauth_token: ghp_fakeAlsoNested000000
                git_protocol: https
                oauth_token: \(Self.fakeGitHub)
                user: someone
            """
        #expect(KeyScan.ghToken(multi) == Self.fakeGitHub)
        let nestedOnly = "github.com:\n    users:\n        someone:\n            oauth_token: ghp_fakeInactive00000000\n    user: someone\n"
        #expect(KeyScan.ghToken(nestedOnly) == nil)
    }

    @Test func crlfFiles_readLikeLF() {
        let zshrc = "# windows editor\r\nexport OPENAI_API_KEY=\(Self.fakeOpenAI)\r\n"
        #expect(KeyScan.exports(in: zshrc) == [KeyScan.Export(name: "OPENAI_API_KEY", line: 2, literal: Self.fakeOpenAI)])
        #expect(KeyScan.ghToken("github.com:\r\n    oauth_token: \(Self.fakeGitHub)\r\n") == Self.fakeGitHub)
    }

    @Test func hashStartsACommentOnlyAfterABlank() {
        #expect(KeyScan.exports(in: "export OPENAI_API_KEY=sk-fake#0000aaaa # note")
            == [KeyScan.Export(name: "OPENAI_API_KEY", line: 1, literal: "sk-fake#0000aaaa")])
        #expect(KeyScan.exports(in: "export OPENAI_API_KEY=\"sk-fake-0000aaaa\"#x").isEmpty)
    }

    @Test("values that are not printable ASCII are not keys", arguments: [
        "sk-fake-\u{FFFD}0000aaaa", "sk-fake-é0000aaaa", "sk-fake-\u{7F}0000aaaa", "sk-fake-\u{200B}0000aaaa",
    ])
    func isRealValue_rejectsNonASCII(value: String) {
        #expect(KeyScan.isRealValue(value) == false)
    }

    /// The Touch ID sheet names each key with its source, names first, paths escaped.
    @Test func ownerSummary_namesEachKeysSource() throws {
        let found = KeyScan.find(KeyScanInput(
            shellFiles: [ShellStartupFile(displayPath: "~/odd\u{1B}dir/.zshrc", contents: "export OPENAI_API_KEY=\(Self.fakeOpenAI)\n")],
            environment: ["ANTHROPIC_API_KEY": "sk-ant-fake-0000dddd"],
            ghHosts: "github.com:\n    oauth_token: \(Self.fakeGitHub)\n"), names: Self.names)
        let offers = KeyPlan.make(found, kept: []).offers
        #expect(KeysScreen.ownerSummary(offers)
            == "keep 3 keys in rv (OPENAI_API_KEY from ~/odd\\u001bdir/.zshrc:1, ANTHROPIC_API_KEY from the environment, GITHUB_TOKEN from gh)")
        #expect(KeysScreen.ownerSummary(Array(offers.dropFirst().prefix(1)))
            == "keep 1 key in rv (ANTHROPIC_API_KEY from the environment)")
        let long = KeyScan.find(KeyScanInput(shellFiles: [ShellStartupFile(
            displayPath: "~/" + String(repeating: "d/", count: 300) + ".zshrc", contents: "export OPENAI_API_KEY=\(Self.fakeOpenAI)\n")]),
            names: Self.names)
        #expect(KeysScreen.ownerSummary(KeyPlan.make(long, kept: []).offers) == "keep 1 key in rv (OPENAI_API_KEY)")
    }

    /// The owner's shell decides which startup files' values count: bash's
    /// files under zsh (and zsh's under bash) are named but never decide.
    @Test func shellPrecedence_followsSHELL() throws {
        let files = [
            ShellStartupFile(displayPath: "~/.zshrc", contents: "export OPENAI_API_KEY=sk-fake-zsh-0000\n"),
            ShellStartupFile(displayPath: "~/.bashrc", contents: "export OPENAI_API_KEY=sk-fake-bash-0000\n"),
        ]
        func scan(_ environment: [String: String]) throws -> FoundKey {
            try #require(KeyScan.find(KeyScanInput(shellFiles: files, environment: environment), names: Self.names).first)
        }
        let zsh = try scan(["SHELL": "/bin/zsh", "OPENAI_API_KEY": "sk-fake-zsh-0000"])
        #expect(zsh.value == FoundKeyValue("sk-fake-zsh-0000"))
        #expect(zsh.valueSighting == .shellFile(path: "~/.zshrc", line: 1))
        #expect(zsh.environmentDiffers == false)
        #expect(zsh.sightings.count == 3)
        let bash = try scan(["SHELL": "/usr/local/bin/bash", "OPENAI_API_KEY": "sk-fake-bash-0000"])
        #expect(bash.valueSighting == .shellFile(path: "~/.bashrc", line: 1))
        #expect(bash.environmentDiffers == false)
        // No known shell: every file counts, the last literal wins.
        #expect(try scan([:]).valueSighting == .shellFile(path: "~/.bashrc", line: 1))
        // `.profile` counts for both.
        let profile = KeyScan.find(KeyScanInput(
            shellFiles: [ShellStartupFile(displayPath: "~/.profile", contents: "export OPENAI_API_KEY=sk-fake-profile-0000\n")],
            environment: ["SHELL": "/bin/zsh"]), names: Self.names)
        #expect(profile.first?.valueSighting == .shellFile(path: "~/.profile", line: 1))
    }

    @Test("gh tokens lose quotes only as a matched pair", arguments: [
        ("'\(KeyDiscoveryTests.fakeGitHub)'", KeyDiscoveryTests.fakeGitHub), ("\"\(KeyDiscoveryTests.fakeGitHub)\"", KeyDiscoveryTests.fakeGitHub), (KeyDiscoveryTests.fakeGitHub, KeyDiscoveryTests.fakeGitHub),
        ("\"\(KeyDiscoveryTests.fakeGitHub)'", nil), ("\"\(KeyDiscoveryTests.fakeGitHub)", nil), ("\(KeyDiscoveryTests.fakeGitHub)\"", nil),
    ] as [(String, String?)])
    func ghToken_stripsOnlyMatchedQuotes(written: String, read: String?) {
        #expect(KeyScan.ghToken("github.com:\n    oauth_token: \(written)\n") == read)
    }

    @Test func ghToken_readsOnlyTheGitHubBlock() {
        let hosts = "ghe.example.com:\n    oauth_token: ghp_fakeEnterprise0000\ngithub.com:\n    oauth_token: \"\(Self.fakeGitHub)\"\n"
        #expect(KeyScan.ghToken(hosts) == Self.fakeGitHub)
        #expect(KeyScan.ghToken("ghe.example.com:\n    oauth_token: ghp_fakeEnterprise0000\n") == nil)
    }

    @Test func value_neverPrints() {
        let value = FoundKeyValue(Self.fakeOpenAI)
        let key = FoundKey(name: "OPENAI_API_KEY", sightings: [.environment], value: value)
        var dumped = ""
        dump(key, to: &dumped)
        for text in ["\(value)", String(describing: value), String(reflecting: value), "\(key)", dumped] {
            #expect(text.contains(Self.fakeOpenAI) == false)
        }
    }

    @Test func plan_offersOnlyNewNamesItCanPlace() throws {
        let found = [
            FoundKey(name: "OPENAI_API_KEY", sightings: [.shellFile(path: "~/.zshrc", line: 3)], value: FoundKeyValue(Self.fakeOpenAI),
                     valueSighting: .shellFile(path: "~/.zshrc", line: 3)),
            FoundKey(name: "ANTHROPIC_API_KEY", sightings: [.shellFile(path: "~/.zshrc", line: 4), .environment], value: FoundKeyValue("sk-ant-fake-0000"),
                     valueSighting: .shellFile(path: "~/.zshrc", line: 4)),
            FoundKey(name: "STRIPE_SECRET_KEY", sightings: [.shellFile(path: "~/.profile", line: 1)], value: nil),
        ]
        let plan = KeyPlan.make(found, kept: ["ANTHROPIC_API_KEY"])
        #expect(plan.offers.map(\.name) == ["OPENAI_API_KEY"])
        #expect(plan.keptButExposed == [KeyExposure(name: "ANTHROPIC_API_KEY", sighting: .shellFile(path: "~/.zshrc", line: 4))])
        let unplaceable = KeyPlan.make([found[0]], kept: [], gateway: { _ in nil })
        #expect(unplaceable.isEmpty)
    }

    @Test func exposures_nameLoginFiles_andTheEnvironmentOnlyWithoutAShellLine() {
        #expect(KeyPlan.exposures(of: "X", sightings: [.environment, .login("vercel")])
            == [KeyExposure(name: "X", sighting: .login("vercel")), KeyExposure(name: "X", sighting: .environment)])
        #expect(KeyPlan.exposures(of: "X", sightings: [.shellFile(path: "~/.zshrc", line: 2), .environment])
            == [KeyExposure(name: "X", sighting: .shellFile(path: "~/.zshrc", line: 2))])
        #expect(KeysScreen.exposureLines([KeyExposure(name: "VERCEL_TOKEN", sighting: .login("vercel"))], kept: false)
            == "◐ vercel's login file still holds VERCEL_TOKEN · agents can read it\n")
    }

    @Test func gate_agentMarkersWinOverATerminal() {
        #expect(KeysGate.decide(interactive: true, agents: []) == .open)
        #expect(KeysGate.decide(interactive: false, agents: []) == .noTerminal)
        #expect(KeysGate.decide(interactive: true, agents: [.claude]) == .agent(.claude))
        #expect(KeysGate.decide(interactive: true, agents: [], ci: true) == .automation)
    }

    @Test func screen_foundIsOneLine_asInV6c() throws {
        let plan = KeyPlan.make([
            FoundKey(name: "OPENAI_API_KEY", sightings: [.shellFile(path: "~/.zshrc", line: 12)], value: FoundKeyValue(Self.fakeOpenAI),
                     valueSighting: .shellFile(path: "~/.zshrc", line: 12)),
            FoundKey(name: "GITHUB_TOKEN", sightings: [.login("gh")], value: FoundKeyValue(Self.fakeGitHub), valueSighting: .login("gh")),
        ], kept: [])
        #expect(KeysScreen.found(plan.offers) == "◆ rv found 2 keys · OPENAI_API_KEY in ~/.zshrc:12 · GITHUB_TOKEN from gh\n")
        #expect(KeysScreen.question(2) == "  Keep them? ⏎ ")
        #expect(KeysScreen.question(1) == "  Keep it? ⏎ ")
    }

    @Test func screen_resultEndsWithOneNextCommand() {
        let text = KeysScreen.result(
            kept: ["OPENAI_API_KEY"], failed: [("GITHUB_TOKEN", "could not store it")],
            exposures: [KeyExposure(name: "OPENAI_API_KEY", sighting: .shellFile(path: "~/.zshrc", line: 12))])
        #expect(text == """
            ✓ Kept. Your agents can use it. They can't leak it.
            ✕ GITHUB_TOKEN not kept: could not store it
            ◐ ~/.zshrc:12 still exports OPENAI_API_KEY · delete that line
            → rv run --secret OPENAI_API_KEY -- <command>

            """)
        #expect(text.split(separator: "\n").filter { $0.hasPrefix("→") }.count == 1)
    }
}
