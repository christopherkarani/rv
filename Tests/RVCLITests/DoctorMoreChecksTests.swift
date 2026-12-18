import Foundation
import RVDomain
import RVIPC
import RVPolicy
import RVPresentation
import Testing
#if os(macOS) || os(Linux)
import RVIsolation
#endif
@testable import RVCLI

/// The same-team re-pin rule (guardrail 6) and its refusals.
@Suite struct TrustRepinRuleTests {
    static let team = "5V273URY46"
    static let sha = String(repeating: "a", count: 64)

    static func signer(_ role: String, team: String = team, id: String? = nil) -> RepinSigner {
        RepinSigner(
            role: role, path: "/Users/c/.local/bin/\(TrustRepinRule.componentName(role))",
            signature: .developerID(identifier: id ?? TrustRepinRule.identifiers[role] ?? "dev.rv.\(role)", team: team, teamName: "Bebop"))
    }

    static let all = [signer("service"), signer("workspaceHost"), signer("cli")]

    static func production(_ role: String, team: String = team) -> RepinEntry {
        RepinEntry(fields: [
            "role": role, "requirement": "anchor apple generic", "requiredIdentifier": TrustRepinRule.identifiers[role] ?? "dev.rv.\(role)",
            "requiredTeamIdentifier": team,
        ])
    }

    static func development(_ role: String, path: String) -> RepinEntry {
        let hash = String(repeating: "3f9a", count: 10)
        return RepinEntry(fields: [
            "role": role, "requirement": "cdhash H\"\(hash)\"", "developmentCDHash": hash,
            "developmentExecutablePath": path,
        ])
    }

    func decide(
        _ entries: [RepinEntry]?, signers: [RepinSigner] = Self.all, untrusted: Set<String> = ["service"],
        dev: [String: RepinSigner.Signature] = [:]
    ) -> RepinDecision {
        TrustRepinRule.decide(entries: entries, signers: signers, untrusted: untrusted, devSigners: dev, manifestSHA256: Self.sha)
    }

    @Test func allTrustedNeedsNothing() {
        #expect(decide([Self.production("service")], untrusted: []) == .notNeeded)
    }

    @Test func sameTeamIsOfferedAndKeepsOtherEntries() throws {
        let ui = RepinEntry(fields: ["role": "operatorUI", "requirement": "x", "requiredIdentifier": "dev.rv.ui", "requiredTeamIdentifier": Self.team])
        guard case .offer(let repin) = decide([Self.production("service"), ui], untrusted: ["service", "workspaceHost"]) else {
            Issue.record("expected an offer")
            return
        }
        #expect(repin.team == Self.team)
        #expect(repin.signer == "Bebop (5V273URY46)")
        #expect(repin.binaries.map(\.role) == ["service", "workspaceHost"])
        #expect(repin.components == "rvd and the box helper")
        #expect(repin.previousSHA256 == Self.sha)
        let written = try #require(RepinManifest.parse(Data(repin.manifest.utf8)))
        #expect(written.map(\.role) == ["service", "operatorUI", "workspaceHost"])
        #expect(written[1] == ui)
        #expect(written[0].fields["requiredIdentifier"] == "dev.rv.rvd")
        #expect(written[0].fields["requirement"] == TrustRepinRule.requirement(identifier: "dev.rv.rvd", team: Self.team))
        #expect(written[2].team == Self.team)
    }

    @Test func refusesAnUnsignedOrDevelopmentBuild() {
        var signers = Self.all
        signers[1].signature = .unsigned
        #expect(decide([Self.production("service")], signers: signers) == .refuse(.unsigned("the box helper")))
        signers[1].signature = .adHoc
        #expect(decide([Self.production("service")], signers: signers) == .refuse(.adHoc("the box helper")))
        signers[1].signature = .invalid
        #expect(decide([Self.production("service")], signers: signers) == .refuse(.invalid("the box helper")))
        signers[1].signature = .notDeveloperID(identifier: "dev.rv.workspaceHost", team: Self.team)
        #expect(decide([Self.production("service")], signers: signers) == .refuse(.notDeveloperID("the box helper", team: Self.team)))
    }

    @Test func refusesAnotherTeam() {
        let other = [Self.signer("service", team: "OTHERTEAM1"), Self.signer("cli", team: "OTHERTEAM1")]
        #expect(decide([Self.production("service")], signers: other) == .refuse(.otherTeam(build: "OTHERTEAM1", manifest: Self.team)))
    }

    @Test func refusesBinariesFromTwoTeams() {
        let mixed = [Self.signer("service"), Self.signer("cli", team: "OTHERTEAM1")]
        #expect(decide([Self.production("service")], signers: mixed) == .refuse(.teamsDiffer(["5V273URY46", "OTHERTEAM1"])))
    }

    @Test func refusesAManifestNamingTwoTeams() {
        let entries = [Self.production("service"), Self.production("cli", team: "OTHERTEAM1")]
        #expect(decide(entries) == .refuse(.manifestNamesTwoTeams(["5V273URY46", "OTHERTEAM1"])))
    }

    @Test func refusesUnhardenedOrInjectableBuilds() {
        var signers = Self.all
        signers[0].hardenedRuntime = false
        #expect(decide([Self.production("service")], signers: signers) == .refuse(.notHardened("rvd")))
        signers[0].hardenedRuntime = true
        signers[0].injectionFree = false
        #expect(decide([Self.production("service")], signers: signers) == .refuse(.injectable("rvd")))
    }

    @Test func refusesAnIdentityAPinCannotHold() {
        let odd = [Self.signer("service", id: "dev.rv.rvd\"; x")]
        #expect(decide([Self.production("service")], signers: odd) == .refuse(.unsafeIdentity("rvd")))
    }

    @Test func refusesWithoutRvdOrAReadableManifest() {
        #expect(decide(nil) == .refuse(.manifestUnreadable))
        #expect(decide([Self.production("cli")], signers: [Self.signer("cli")], untrusted: ["cli"]) == .refuse(.rvdMissing))
    }

    /// Security review S1: a development cdhash pin is never widened to a
    /// team pin, even from the same team.
    @Test func aDevelopmentPinFromTheSameTeamIsStillRefused() {
        let path = "/Library/Application Support/RV/phase2a-development/rvd"
        let decision = decide(
            [Self.development("service", path: path)],
            dev: [path: .developerID(identifier: "dev.rv.rvd", team: Self.team, teamName: nil)])
        #expect(decision == .refuse(.devPinOtherSigner("service")))
    }

    /// Security review M1: another team-signed rv binary copied over a
    /// role's path is never pinned for that role.
    @Test func anotherComponentAtARolesPathIsRefused() {
        var signers = Self.all
        signers[2] = Self.signer("cli", id: "dev.rv.rv-microvm")
        #expect(decide([Self.production("service")], signers: signers, untrusted: ["cli"])
            == .refuse(.wrongComponent("rv", found: "dev.rv.rv-microvm")))
        var entry = Self.production("cli")
        entry.fields["requiredIdentifier"] = "dev.rv.rv-microvm"
        #expect(decide([Self.production("service"), entry], untrusted: ["cli"])
            == .refuse(.wrongComponent("rv", found: "dev.rv.rv-microvm")))
    }

    @Test func anAdHocDevelopmentPinIsRefused() {
        let path = "/Library/Application Support/RV/phase2a-development/rvd"
        #expect(decide([Self.development("service", path: path)], dev: [path: .adHoc]) == .refuse(.devPinOtherSigner("service")))
        #expect(decide([Self.development("service", path: path)]) == .refuse(.devPinOtherSigner("service")))
    }

    @Test func aManifestWithNoTeamAtAllIsRefused() {
        let path = "/Library/Application Support/RV/phase2a-development/rv-ui"
        let ui = Self.development("operatorUI", path: path)
        #expect(decide([ui], untrusted: ["service"]) == .refuse(.noTeamToMatch))
    }

    @Test func aDevelopmentPinOfAnotherTeamIsRefusedEvenWhenTheTeamIsNamed() {
        let path = "/Library/Application Support/RV/phase2a-development/rv-workspace-host"
        let entries = [Self.production("service"), Self.development("workspaceHost", path: path)]
        #expect(decide(entries, untrusted: ["workspaceHost"], dev: [path: .developerID(identifier: "x", team: "OTHERTEAM1", teamName: nil)])
            == .refuse(.devPinOtherSigner("workspaceHost")))
    }

    @Test func manifestParseRejectsNonStringValues() {
        #expect(RepinManifest.parse(Data(#"[{"role":"service","x":1}]"#.utf8)) == nil)
        #expect(RepinManifest.parse(Data(#"{"role":"service"}"#.utf8)) == nil)
        #expect(RepinManifest.parse(Data(#"[{"requirement":"x"}]"#.utf8)) == nil)
    }

    @Test func manifestRenderEscapes() {
        let entry = RepinEntry(fields: ["role": "cli", "requirement": "identifier \"a\\b\"\n"])
        #expect(RepinManifest.render([entry]) == #"[{"role":"cli","requirement":"identifier \"a\\b\"\u000a"}]"# + "\n")
        #expect(RepinManifest.parse(Data(RepinManifest.render([entry]).utf8)) == [entry])
    }
}

/// The privileged command: every value quoted, nothing reaches the shell bare.
@Suite struct AdminScriptTests {
    static let nasty = [
        "plain", "it's", "'; rm -rf / #", "$(touch /tmp/rv-pwned)", "`id`", "a\"b\\c", "$HOME", "* ?", "",
    ]

    /// `/bin/sh -c 'printf %s <quoted>'` prints the value back unchanged.
    @Test func quotingRoundTripsThroughTheShell() throws {
        for value in Self.nasty {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "printf %s \(AdminScript.quote(value))"]
            let out = Pipe()
            process.standardOutput = out
            try process.run()
            process.waitUntilExit()
            let printed = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            #expect(printed == value)
        }
        #expect(FileManager.default.fileExists(atPath: "/tmp/rv-pwned") == false)
    }

    /// The inverse of AppleScript's `\\` and `\"` escapes; nil on a bare `"`.
    static func unescapeAppleScript(_ literal: String) -> String? {
        guard literal.hasPrefix("\""), literal.hasSuffix("\""), literal.count >= 2 else { return nil }
        var out = ""
        var escaped = false
        for character in literal.dropFirst().dropLast() {
            if escaped {
                guard character == "\\" || character == "\"" else { return nil }
                out.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                return nil
            } else {
                out.append(character)
            }
        }
        return escaped ? nil : out
    }

    @Test func appleScriptStringsHaveNoBareQuote() {
        for value in Self.nasty + [#"\"; do shell script "id"#] {
            #expect(Self.unescapeAppleScript(AdminScript.appleScriptString(value)) == value)
        }
    }

    static func repin(path: String = "/Users/c/.local/bin/rvd") -> DoctorRepin {
        DoctorRepin(
            team: "5V273URY46", teamName: "Bebop",
            binaries: [DoctorPinnedBinary(role: "service", path: path, identifier: "dev.rv.rvd")],
            manifest: "[{\"role\":\"service\"}]\n", previousSHA256: String(repeating: "b", count: 64))
    }

    @Test func repinChecksTheManifestThenEachSignatureThenWritesAtomically() throws {
        let commands = try #require(AdminScript.repinCommands(Self.repin()))
        #expect(commands[0].contains("/usr/bin/shasum -a 256 < '/Library/Application Support/RV/peer-trust.json'"))
        #expect(commands[0].contains("'\(String(repeating: "b", count: 64))'"))
        #expect(commands[1].hasPrefix("/usr/bin/codesign --verify --strict -R '=anchor apple generic and identifier \"dev.rv.rvd\""))
        #expect(commands[1].contains("certificate leaf[subject.OU] = \"5V273URY46\"' '/Users/c/.local/bin/rvd'"))
        let tail = Array(commands.suffix(7))
        #expect(tail[0] == "t=\"$(/usr/bin/mktemp '/Library/Application Support/RV/.peer-trust.XXXXXX')\"")
        #expect(tail[2] == "/usr/bin/printf '%s' '\(Data("[{\"role\":\"service\"}]\n".utf8).base64EncodedString())' | /usr/bin/base64 -D > \"$t\"")
        #expect(tail[3] == "/usr/sbin/chown root:wheel \"$t\"")
        #expect(tail[4] == "/bin/chmod -N \"$t\"")
        #expect(tail[5] == "/bin/chmod 0644 \"$t\"")
        #expect(tail[6] == "/bin/mv -f \"$t\" '/Library/Application Support/RV/peer-trust.json'")
    }

    @Test func aHostilePathStaysOneQuotedWord() throws {
        let path = "/Users/c/x'; touch /tmp/rv-pwned; echo '"
        let commands = try #require(AdminScript.repinCommands(Self.repin(path: path)))
        #expect(commands[1].contains(AdminScript.quote(path)))
        let script = AdminScript.appleScript(commands, prompt: "rv wants to: \"pin\".")
        #expect(script.hasPrefix("do shell script \""))
        #expect(script.hasSuffix("with administrator privileges"))
        let literal = String(script.dropFirst("do shell script ".count))
        let body = try #require(literal.range(of: "\" with prompt ").map { String(literal[..<$0.lowerBound]) + "\"" })
        #expect(Self.unescapeAppleScript(body) == AdminScript.shellLine(commands))
    }

    @Test func refusesLineBreaksAndBadHashes() {
        #expect(AdminScript.repinCommands(Self.repin(path: "/Users/c/a\nb")) == nil)
        var repin = Self.repin()
        repin.previousSHA256 = "zz"
        #expect(AdminScript.repinCommands(repin) == nil)
        #expect(AdminScript.commands([.restartJudge]) == nil)
    }

    @Test func shellLineFixesPathAndStopsOnFailure() {
        #expect(AdminScript.shellLine(["true"]) == "set -eu; PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH; umask 022; cd /; true")
    }
}

/// Each classifier, facts in and finding out.
@Suite struct DoctorMoreClassifierTests {
    static let paths = OwnedPaths(home: testHomeDirectory("/Users/c"))

    @Test func refusedRepinPrintsTheSigningLine() throws {
        let facts = DoctorMoreFacts.Repin(
            decision: .refuse(.adHoc("rvd")), entries: [TrustRepinRuleTests.production("service")],
            signers: [RepinSigner(role: "service", path: "/x", signature: .adHoc)], untrusted: ["service"])
        let check = try #require(DoctorMoreChecks.repin(facts, paths: Self.paths))
        #expect(check.row == .rvd)
        #expect(check.severity == .fail)
        #expect(check.action == nil)
        #expect(check.tier == .you)
        #expect(check.body[0] == "pinned for rvd: Developer ID dev.rv.rvd (5V273URY46)")
        #expect(check.body[1] == "this rv: a development build (ad-hoc signed)")
        #expect(check.body[2].hasPrefix("rv won't pin it: rvd is a development build (ad-hoc signed)."))
        #expect(check.fix?.contains("Scripts/phase2a-development-trust.sh install --host /Users/c/.local/bin/rv-workspace-host") == true)
        #expect(check.supersedes.contains("daemon-trust"))
    }

    @Test func offeredRepinIsAPasswordFixInTheBoxesRowForTheHelper() throws {
        let repin = AdminScriptTests.repin()
        let facts = DoctorMoreFacts.Repin(
            decision: .offer(repin), entries: [], signers: [TrustRepinRuleTests.signer("service")], untrusted: ["workspaceHost"])
        let check = try #require(DoctorMoreChecks.repin(facts, paths: Self.paths))
        #expect(check.row == .boxes)
        #expect(check.action == .repin(repin))
        #expect(check.tier == .password)
        #expect(check.body.last == "this rv: Developer ID, Bebop (5V273URY46), signature valid")
        #expect(DoctorMoreChecks.repin(.init(decision: .notNeeded, entries: [], signers: [], untrusted: []), paths: Self.paths) == nil)
    }

    @Test func approvals() throws {
        let unsigned = try #require(DoctorMoreChecks.approvals(.init(signature: .adHoc, agentLoaded: true, releaseBuild: false)))
        #expect(unsigned.fix == "RV_CUSTODIAN_PROVISIONING_PROFILE=<profile> Scripts/sign-macos.sh <stage>")
        let release = try #require(DoctorMoreChecks.approvals(.init(signature: .unsigned, agentLoaded: true, releaseBuild: true)))
        #expect(release.fix == SetupRun.reinstallHint)
        let signed = RepinSigner.Signature.developerID(identifier: "dev.rv.mcp-custodian", team: "T", teamName: nil)
        let down = try #require(DoctorMoreChecks.approvals(.init(signature: signed, agentLoaded: false, releaseBuild: true)))
        #expect(down.action == .reloadCustodian)
        #expect(DoctorMoreChecks.approvals(.init(signature: signed, agentLoaded: true, releaseBuild: true)) == nil)
    }

    static func vm(silicon: Bool = true, major: Int = 26, virt: Bool? = true, free: UInt64? = 50_000_000_000, files: Int = 0)
        -> DoctorMoreFacts.MicroVM
    {
        .init(appleSilicon: silicon, macOSMajor: major, virtualizationAllowed: virt, freeBytes: free, unattachedImageFiles: files)
    }

    @Test func microVMPrerequisitesOnlyExplain() throws {
        #expect(DoctorMoreChecks.microVMHost(Self.vm(), minimumMacOS: 26) == nil)
        #expect(DoctorMoreChecks.microVMHost(Self.vm(virt: nil), minimumMacOS: 26) == nil)
        let intel = try #require(DoctorMoreChecks.microVMHost(Self.vm(silicon: false), minimumMacOS: 26))
        #expect(intel.body == ["The micro-VM needs Apple silicon. Boxes use the cage instead."])
        #expect(intel.action == nil && intel.tier == .info)
        let old = try #require(DoctorMoreChecks.microVMHost(Self.vm(major: 15), minimumMacOS: 26))
        #expect(old.body[0].hasPrefix("The micro-VM needs macOS 26 or later; this Mac runs macOS 15."))
        let virt = try #require(DoctorMoreChecks.microVMHost(Self.vm(virt: false), minimumMacOS: 26))
        #expect(virt.body[0].hasPrefix("Virtualization isn't allowed here"))
    }

    @Test func lowDiskOffersTidyOnlyWithUnattachedFiles() throws {
        #expect(DoctorMoreChecks.microVMDisk(Self.vm()) == nil)
        let none = try #require(DoctorMoreChecks.microVMDisk(Self.vm(free: 6_200_000_000)))
        #expect(none.body[0] == "6.2 GB is free; a box needs 10 GB.")
        #expect(none.action == nil)
        let some = try #require(DoctorMoreChecks.microVMDisk(Self.vm(free: 6_200_000_000, files: 3)))
        #expect(some.action == .tidyImageFiles(count: 3))
        #expect(some.tier == .oneYes)
    }

    /// N20, 14 Dec: 28 unattached image files never reached the glance
    /// because only a low-disk Mac mentioned them.
    @Test func unusedImageFilesShowWithDiskToSpare() throws {
        #expect(DoctorMoreChecks.imageFiles(Self.vm()) == nil)
        let some = try #require(DoctorMoreChecks.imageFiles(Self.vm(files: 28)))
        #expect(some.what == "28 old box disk images that nothing uses")
        #expect(some.rowNote == "28 old box disk images")
        #expect(some.action == .tidyImageFiles(count: 28))
        #expect(some.tier == .oneYes && some.severity == .warn)
        let one = try #require(DoctorMoreChecks.imageFiles(Self.vm(files: 1)))
        #expect(one.what == "1 old box disk image that nothing uses")
        // Low disk already offers the same tidy: said once.
        #expect(DoctorMoreChecks.imageFiles(Self.vm(free: 6_200_000_000, files: 3)) == nil)
    }

    @Test func onlyUnattachedImageFilesAreTidied() {
        let plan = BoxTidyPlan(
            kept: [], moves: [.imageFile(path: "/a"), .attachedImage(path: "/b", device: "/dev/disk9")],
            expired: [BoxTrashEntry(path: "/t", trashedAt: Date(timeIntervalSince1970: 0))], hold: nil)
        let only = DoctorCheckFix.onlyUnattachedFiles(plan)
        #expect(only.moves == [.imageFile(path: "/a")])
        #expect(only.expired.isEmpty)
    }

    @Test func agentImage() throws {
        #expect(DoctorMoreChecks.agentImage(.init(version: "2026.12.0", reference: "r:1", published: true, ready: true)) == nil)
        #expect(DoctorMoreChecks.agentImage(.init(version: "2026.12.0", reference: "r:1", published: true, ready: nil)) == nil)
        let pull = try #require(DoctorMoreChecks.agentImage(.init(version: "2026.12.0", reference: "r:1", published: true, ready: false)))
        #expect(pull.action == .prepareAgentImage(reference: "r:1", version: "2026.12.0"))
        let build = try #require(DoctorMoreChecks.agentImage(.init(version: "2026.12.0", reference: "r:1", published: false, ready: false)))
        #expect(build.action == nil)
        #expect(build.body.contains { $0.hasPrefix("No agent image 2026.12.0 has been published yet") })
        #expect(build.fix == "Packages/rv-microvm/image/build.sh --oci arm64 /tmp/rv-agent-image && rv-microvm prepare --image r:1 --load /tmp/rv-agent-image")
    }

    @Test func expiredLogins() {
        let now = Date(timeIntervalSince1970: 1_000)
        let found = DoctorMoreProbes.expiredKeys(
            [("GEMINI_API_KEY", Date(timeIntervalSince1970: 999)), ("OPENAI_API_KEY", Date(timeIntervalSince1970: 2_000)),
             ("CLAUDE_CODE_OAUTH_TOKEN", nil)], now: now)
        #expect(found == [.init(name: "Your Gemini key", provider: "agy")])
        let check = DoctorMoreChecks.login(.init(name: "Codex's sign-in", provider: "codex"))
        #expect(check.what == "Codex's sign-in expired")
        #expect(check.fix == "rv auth login codex")
        #expect(check.tier == .you && check.action == nil)
    }

    @Test func codexSignInNeedsANewSignInOnlyAfterARefusal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-more-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(DoctorMoreProbes.expiredLogins(configDirectory: root).isEmpty)
        let file = OAuthRefreshBlock.stateFile(CodexChatGPTLogin.refreshItem, configDirectory: root)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"recovery":"retry","token":"x"}"#.utf8).write(to: file)
        #expect(DoctorMoreProbes.expiredLogins(configDirectory: root).isEmpty)
        try Data(#"{"recovery":"reauthorize","token":"x"}"#.utf8).write(to: file)
        #expect(DoctorMoreProbes.expiredLogins(configDirectory: root) == [.init(name: "Codex's sign-in", provider: "codex")])
    }

    @Test func pathOrderNamesTheFileAndTheLine() throws {
        let installed = "/Users/c/.local/bin/rv"
        let executables: Set = [installed, "/opt/homebrew/bin/rv"]
        let rc = "export X=1\n# PATH=/opt/homebrew/bin:$PATH\neval \"$(/opt/homebrew/bin/brew shellenv)\" # PATH\n"
        let facts = try #require(DoctorMoreProbes.pathOrder(
            pathEntries: ["/opt/homebrew/bin", "/Users/c/.local/bin"], installed: installed, home: "/Users/c",
            isExecutable: executables.contains, resolve: { $0 }, read: { $0 == "/Users/c/.zprofile" ? rc : nil }))
        #expect(facts.first == "/opt/homebrew/bin/rv")
        #expect(facts.rcLine == "~/.zprofile:3")
        let check = DoctorMoreChecks.pathOrder(facts)
        #expect(check.row == .agents && check.tier == .you && check.action == nil)
        #expect(check.body == ["Your shell runs /opt/homebrew/bin/rv, not /Users/c/.local/bin/rv.", "~/.zprofile:3 puts it first."])
        // The installed rv first, or a link to it, is fine.
        #expect(DoctorMoreProbes.pathOrder(
            pathEntries: ["/Users/c/.local/bin", "/opt/homebrew/bin"], installed: installed, home: "/Users/c",
            isExecutable: executables.contains, resolve: { $0 }, read: { _ in nil }) == nil)
        #expect(DoctorMoreProbes.pathOrder(
            pathEntries: ["/opt/homebrew/bin"], installed: installed, home: "/Users/c",
            isExecutable: executables.contains, resolve: { _ in installed }, read: { _ in nil }) == nil)
    }

    @Test func openCodeTwoWithTheOldPlugin() throws {
        #expect(DoctorMoreProbes.openCodeVersion(packageJSON: Data(#"{"name":"opencode-ai","version":"2.1.0"}"#.utf8)) == "2.1.0")
        #expect(DoctorMoreProbes.openCodeVersion(packageJSON: Data(#"{"name":"left-pad","version":"2.1.0"}"#.utf8)) == nil)
        #expect(DoctorMoreProbes.pluginLoadsInV2("export const RvGuard = async (ctx) => {}") == false)
        #expect(DoctorMoreProbes.pluginLoadsInV2("export default { id: \"rv\", server, setup }"))
        let check = try #require(DoctorMoreChecks.openCode(.init(version: "2.1.0", pluginLoadsInV2: false)))
        #expect(check.what == "OpenCode 2 can't load rv's plugin")
        #expect(check.action == nil && check.severity == .fail)
        #expect(DoctorMoreChecks.openCode(.init(version: "1.19.6", pluginLoadsInV2: false)) == nil)
        #expect(DoctorMoreChecks.openCode(.init(version: "2.1.0", pluginLoadsInV2: true)) == nil)
    }

    @Test func judgeOnButNotAnswering() throws {
        let down = try #require(DoctorMoreChecks.judge(.init(poolLoaded: false, poolWarning: nil, modelInstalled: true, canRestart: true)))
        #expect(down.action == .restartJudge && down.row == .rules && down.rowNote == "judge not answering")
        let warned = try #require(DoctorMoreChecks.judge(.init(poolLoaded: true, poolWarning: "pool stuck", modelInstalled: true, canRestart: false)))
        #expect(warned.action == nil && warned.fix == "rv setup")
        let model = try #require(DoctorMoreChecks.judge(.init(poolLoaded: true, poolWarning: nil, modelInstalled: false, canRestart: true)))
        #expect(model.what == "Judge is on but its model is missing")
        #expect(DoctorMoreChecks.judge(.init(poolLoaded: true, poolWarning: nil, modelInstalled: true, canRestart: true)) == nil)
    }

    @Test func teamNameFromTheLeafSummary() {
        #expect(TrustRepinProbeWords.organization(fromSummary: "Developer ID Application: Bebop (5V273URY46)") == "Bebop")
        #expect(TrustRepinProbeWords.organization(fromSummary: "no colon") == nil)
    }

    /// Doctor shows a check once: the older problem rows it says better go.
    @Test func checksReplaceTheRowsTheySupersede() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-more-run-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var environment = DoctorEnvironment(
            home: try #require(HomeDirectory(validating: root.path)), pathEntries: [], fileManager: .default,
            launchAgentLoaded: false)
        environment.install = DoctorInstallProbes(
            userID: 501, launchd: nil, trustManifest: .valid,
            daemonTrust: DoctorServiceTrust(source: "manifest", satisfied: false, reason: "untrusted"))
        environment.more = { _, _ in
            var facts = DoctorMoreFacts()
            facts.repin = .init(decision: .refuse(.adHoc("rvd")), entries: [], signers: [], untrusted: ["service"])
            facts.logins = [.init(name: "Your Gemini key", provider: "agy")]
            return facts
        }
        let outcome = DoctorRun.run(
            environment: environment,
            diagnostics: .local(ServiceFallbackDiagnostic(cause: .down, corePacksReady: true)),
            appearance: .robot)
        #expect(outcome.stdout.contains("\"trust-pin\""))
        #expect(outcome.stdout.contains("\"daemon-trust\"") == false)
        #expect(outcome.stdout.contains("\"login-expired-agy\""))
        #expect(outcome.stdout.contains("boxes"))
    }
}

/// rvd's launch agent without `ProcessType` Interactive is throttled by launchd.
@Suite struct RvdThrottleCheckTests {
    static let paths = OwnedPaths(home: testHomeDirectory("/Users/c"))

    static func plist(_ processType: String?) -> Data {
        var dict: [String: Any] = ["Label": "dev.rv.evaluate"]
        if let processType { dict["ProcessType"] = processType }
        return (try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)) ?? Data()
    }

    @Test func aPlistWithoutProcessTypeIsFlaggedWithSetupAsTheFix() throws {
        let facts = try #require(DoctorMoreProbes.rvdLaunchAgent(plist: Self.plist(nil)))
        let check = try #require(DoctorMoreChecks.rvdThrottled(facts, paths: Self.paths))
        #expect(check.id == "rvd-throttled")
        #expect(check.row == .rvd)
        #expect(check.fix == "rv setup")
        #expect(check.detail.contains("no ProcessType"))
    }

    @Test func backgroundIsFlagged() throws {
        let facts = try #require(DoctorMoreProbes.rvdLaunchAgent(plist: Self.plist("Background")))
        #expect(DoctorMoreChecks.rvdThrottled(facts, paths: Self.paths)?.detail.contains("ProcessType Background") == true)
    }

    @Test func interactiveIsFine() throws {
        let facts = try #require(DoctorMoreProbes.rvdLaunchAgent(plist: Self.plist("Interactive")))
        #expect(DoctorMoreChecks.rvdThrottled(facts, paths: Self.paths) == nil)
    }

    @Test func noPlistMeansNoCheck() {
        #expect(DoctorMoreProbes.rvdLaunchAgent(path: "/nonexistent/dev.rv.evaluate.plist") == nil)
        var facts = DoctorMoreFacts()
        facts.rvdLaunchAgent = nil
        #expect(DoctorMoreChecks.checks(facts, paths: Self.paths, minimumMacOS: 15).contains { $0.id == "rvd-throttled" } == false)
    }

    @Test func theShippedTemplateIsInteractive() throws {
        let text = try LaunchAgentTemplate.rendered(rvdPath: "/Users/c/.local/bin/rvd")
        let facts = try #require(DoctorMoreProbes.rvdLaunchAgent(plist: Data(text.utf8)))
        #expect(facts.processType == "Interactive")
    }
}
