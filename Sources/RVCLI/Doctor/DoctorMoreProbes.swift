#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIPC
import RVIsolation
import RVPresentation
import RVSecrets
#if os(macOS)
import Security
#endif

/// Reads `DoctorMoreFacts` from the machine. Cheap and offline: no
/// network call; the one helper process (`rv-microvm status`) is bounded.
enum DoctorMoreProbes {
    static func live(
        paths: OwnedPaths, pathEntries: [String], install: DoctorInstallProbes?,
        diagnostics: ServiceDiagnosticResult, judgeEnabled: Bool, unattachedImageFiles: Int
    ) -> DoctorMoreFacts {
        var facts = DoctorMoreFacts()
        facts.path = pathOrder(
            pathEntries: pathEntries, installed: paths.localRv, home: paths.home.rawValue,
            isExecutable: { FileManager.default.isExecutableFile(atPath: $0) },
            resolve: { canonical($0) }, read: { try? String(contentsOfFile: $0, encoding: .utf8) })
        facts.openCode = openCode(paths: paths, pathEntries: pathEntries)
        facts.logins = expiredLogins(configDirectory: URL(fileURLWithPath: paths.configDirectory, isDirectory: true))
        #if os(macOS)
        facts.repin = TrustRepinProbe.live(paths: paths, install: install)
        facts.rvdLaunchAgent = rvdLaunchAgent(path: paths.launchAgent)
        facts.approvals = approvals(paths: paths, install: install)
        let microVM = microVM(home: paths.home.rawValue, unattachedImageFiles: unattachedImageFiles)
        facts.microVM = microVM
        if microVM.appleSilicon, microVM.macOSMajor >= BoxAgentPreflight.minimumMacOS,
           microVM.virtualizationAllowed != false {
            facts.agentImage = agentImage()
        }
        if judgeEnabled, let install, install.launchd != nil {
            let judge = SetupRun.judgeExecutable(rvdPath: paths.localRvd)
            facts.judge = DoctorMoreFacts.Judge(
                poolLoaded: install.judgeLoaded, poolWarning: judgePoolWarning(diagnostics),
                modelInstalled: install.judgeBundleInstalled,
                canRestart: FileManager.default.isExecutableFile(atPath: judge))
        }
        #elseif os(Linux)
        if LinuxBoxSupport.isOpen(.box) {
            let box = linuxBox(
                LinuxHostProbe.facts(.live()), free: freeBytes(home: paths.home.rawValue),
                lighter: LinuxBoxSupport.isOpen(.cageFallback))
            facts.linuxBox = box
            // A first box downloads its image by itself, so only a machine
            // that had a box can miss one.
            if box.blocked == nil, hadBox() { facts.agentImage = agentImage() }
        }
        facts.tokenFiles = tokenFiles(
            configDirectory: URL(fileURLWithPath: paths.configDirectory, isDirectory: true))
        #endif
        return facts
    }

    // MARK: - Boxes

    static func freeBytes(home: String) -> UInt64? {
        ((try? FileManager.default.attributesOfFileSystem(forPath: home))?[.systemFreeSize] as? NSNumber)?.uint64Value
    }

    /// `lighter`: whether this rv has the lighter box.
    static func linuxBox(_ machine: LinuxHostFacts, free: UInt64?, lighter: Bool) -> DoctorMoreFacts.LinuxBox {
        let block = LinuxBoxBlock(machine)
        var box = DoctorMoreFacts.LinuxBox(blocked: block?.reason, fix: block?.fix, freeBytes: free)
        if lighter, block != nil, case .success = LinuxWallChoice.cage(machine) { box.lighter = true }
        return box
    }

    static func agentImage() -> DoctorMoreFacts.AgentImage? {
        let image = BoxAgentImage.current
        // Doctor opens no box, so no folder is the workspace. The folder it
        // runs in would be: from home, ~/.local/bin/rv-microvm sits inside
        // it, locate refuses it, and the image check silently never ran.
        guard let options = MicroVMLaunchOptions(image: image.reference),
              let helper = MicroVMHelper.locate(workspace: MicroVMHelper.noWorkspace, guest: .linux)
        else { return nil }
        return DoctorMoreFacts.AgentImage(
            version: image.version, reference: image.reference, published: image.digest != nil,
            ready: WorkspaceMicroVM.imageReady(options, helper: helper))
    }

    #if os(Linux)
    /// Whether a project ever had a box here: its disks stay.
    private static func hadBox() -> Bool {
        guard let projects = MicroVMHelper.currentStateRoot().map({ $0 + "/projects" }) else { return false }
        return (try? FileManager.default.contentsOfDirectory(atPath: projects))?.isEmpty == false
    }
    #endif

    // MARK: - rvd launch agent

    /// The installed rvd plist's `ProcessType`; nil when there is no
    /// readable plist (not installed: other rows say so).
    static func rvdLaunchAgent(path: String) -> DoctorMoreFacts.RvdLaunchAgent? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return rvdLaunchAgent(plist: data)
    }

    static func rvdLaunchAgent(plist data: Data) -> DoctorMoreFacts.RvdLaunchAgent? {
        guard let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = object as? [String: Any]
        else { return nil }
        return DoctorMoreFacts.RvdLaunchAgent(processType: dict["ProcessType"] as? String)
    }

    // MARK: - PATH

    /// The first `rv` on PATH, when it is not the one rv installed (by
    /// path after links), with the shell file line that puts its folder
    /// first when one plainly does. Nil when the installed rv is missing,
    /// is first, or no rv is on PATH.
    static func pathOrder(
        pathEntries: [String], installed: String, home: String,
        isExecutable: (String) -> Bool, resolve: (String) -> String?, read: (String) -> String?
    ) -> DoctorMoreFacts.PathOrder? {
        guard isExecutable(installed) else { return nil }
        let first = pathEntries.lazy.filter { $0.hasPrefix("/") }
            .map { ($0.hasSuffix("/") ? String($0.dropLast()) : $0) + "/rv" }
            .first(where: isExecutable)
        guard let first else { return nil }
        let same = first == installed || (resolve(first) != nil && resolve(first) == resolve(installed))
        guard same == false else { return nil }
        let folder = (first as NSString).deletingLastPathComponent
        let shown = home.count > 1 && folder.hasPrefix(home + "/") ? "~" + String(folder.dropFirst(home.count)) : folder
        var rcLine: String?
        for name in [".zshrc", ".zprofile", ".zshenv", ".bashrc", ".bash_profile", ".profile"] {
            guard let text = read(home + "/" + name) else { continue }
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                // Homebrew's own line, `eval "$(/opt/homebrew/bin/brew shellenv)"`,
                // sets PATH without naming it.
                let named = trimmed.contains(folder) || trimmed.contains(shown)
                let brew = trimmed.contains("brew shellenv") && (named || folder == "/opt/homebrew/bin")
                guard trimmed.hasPrefix("#") == false, brew || (named && trimmed.contains("PATH")) else { continue }
                rcLine = "~/\(name):\(index + 1)"
                break
            }
            if rcLine != nil { break }
        }
        return DoctorMoreFacts.PathOrder(first: DisplayedText.field(first), installed: installed, rcLine: rcLine)
    }

    static func canonical(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    // MARK: - OpenCode

    /// OpenCode's version from the package.json beside its executable,
    /// and whether rv's plugin has OpenCode 2's shape. Nil without rv's
    /// plugin, without OpenCode on PATH, or when its version can't be read.
    static func openCode(paths: OwnedPaths, pathEntries: [String]) -> DoctorMoreFacts.OpenCode? {
        guard let plugin = try? String(contentsOfFile: paths.openCodePlugin, encoding: .utf8) else { return nil }
        let executable = pathEntries.lazy.filter { $0.hasPrefix("/") }.map { $0 + "/opencode" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let executable, let real = canonical(executable) else { return nil }
        var folder = (real as NSString).deletingLastPathComponent
        for _ in 0..<4 {
            if let data = FileManager.default.contents(atPath: folder + "/package.json"),
               let version = openCodeVersion(packageJSON: data) {
                return DoctorMoreFacts.OpenCode(version: version, pluginLoadsInV2: pluginLoadsInV2(plugin))
            }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return nil
    }

    /// The version of an OpenCode package (`opencode-ai`, `@opencode/cli`, `opencode`).
    static func openCodeVersion(packageJSON: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: packageJSON)) as? [String: Any],
              let name = object["name"] as? String, ["opencode-ai", "@opencode/cli", "opencode"].contains(name),
              let version = object["version"] as? String, version.isEmpty == false
        else { return nil }
        return version
    }

    /// OpenCode 2 loads only a plugin module with a default export.
    static func pluginLoadsInV2(_ text: String) -> Bool {
        text.contains("export default")
    }

    // MARK: - Logins

    /// Agent logins rv holds that their provider will refuse: Codex's
    /// ChatGPT sign-in whose refresh token was rejected (rv's recorded
    /// block), and an agent key past the expiry it was stored with.
    static func expiredLogins(configDirectory: URL, now: Date = Date()) -> [DoctorMoreFacts.ExpiredLogin] {
        var out: [DoctorMoreFacts.ExpiredLogin] = []
        if OAuthRefreshBlock.needsSignIn(CodexChatGPTLogin.refreshItem, configDirectory: configDirectory) {
            out.append(DoctorMoreFacts.ExpiredLogin(name: "Codex's sign-in", provider: BoxAgentLogin.codex.rawValue))
        }
        guard case .success(let configuration) = SecretsConfiguration.load(configDirectory: configDirectory) else {
            return out
        }
        return out + expiredKeys(configuration.secrets.map { ($0.name, $0.expires) }, now: now)
    }

    /// Agent keys past their expiry: `GEMINI_API_KEY` → `Your Gemini key`.
    static func expiredKeys(_ secrets: [(name: String, expires: Date?)], now: Date) -> [DoctorMoreFacts.ExpiredLogin] {
        let agents: [(secret: String, name: String, provider: String)] = [
            ("GEMINI_API_KEY", "Your Gemini key", BoxAgentLogin.agy.rawValue),
            ("OPENAI_API_KEY", "Your OpenAI key", BoxAgentLogin.codex.rawValue),
            ("CLAUDE_CODE_OAUTH_TOKEN", "Claude's sign-in", BoxAgentLogin.claude.rawValue),
        ]
        return agents.compactMap { agent in
            guard let secret = secrets.first(where: { $0.name == agent.secret }), let expires = secret.expires,
                  expires <= now else { return nil }
            return DoctorMoreFacts.ExpiredLogin(name: agent.name, provider: agent.provider)
        }
    }

    // MARK: - Judge

    static func judgePoolWarning(_ diagnostics: ServiceDiagnosticResult) -> String? {
        guard case .xpc(let snapshot, _) = diagnostics else { return nil }
        return snapshot.checks.first { $0.id == .judgePool && $0.status == .warning }?.message
    }

    #if os(macOS)
    // MARK: - macOS

    static func approvals(paths: OwnedPaths, install: DoctorInstallProbes?) -> DoctorMoreFacts.Approvals? {
        guard FileManager.default.fileExists(atPath: paths.approvalsApp) else { return nil }
        let loaded = install.map { probes in
            LaunchAgentProbe.observe(
                label: SetupRun.custodianLaunchAgentLabel, userID: probes.userID, launchctl: ProcessLaunchctl())
        }.map { $0.loadedInGui || $0.loadedInUser }
        var release = false
        if case .developerID = TrustRepinProbe.signature(paths.localRvd).signature { release = true }
        return DoctorMoreFacts.Approvals(
            signature: TrustRepinProbe.signature(paths.custodianAppExecutable).signature,
            agentLoaded: loaded, releaseBuild: release)
    }

    static func microVM(home: String, unattachedImageFiles: Int) -> DoctorMoreFacts.MicroVM {
        DoctorMoreFacts.MicroVM(
            appleSilicon: sysctlFlag("hw.optional.arm64") == true,
            macOSMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
            virtualizationAllowed: sysctlFlag("kern.hv_support"),
            freeBytes: freeBytes(home: home), unattachedImageFiles: unattachedImageFiles)
    }

    /// A 0/1 sysctl; nil when it can't be read.
    static func sysctlFlag(_ name: String) -> Bool? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return value != 0
    }
    #endif
}

#if os(macOS)
/// The re-pin's facts from the installed manifest and this rv's
/// signatures (Security framework, on-disk code).
enum TrustRepinProbe {
    static func live(paths: OwnedPaths, install: DoctorInstallProbes?) -> DoctorMoreFacts.Repin? {
        guard let install, install.trustManifest == .valid,
              case .manifest(_) = ProtectedPeerTrustConfiguration.hookTrustSource(),
              let data = FileManager.default.contents(atPath: DoctorInstallChecks.trustManifestPath)
        else { return nil }
        let entries = RepinManifest.parse(data)
        let binaries = [("service", paths.localRvd), ("workspaceHost", paths.localWorkspaceHost), ("cli", paths.localRvCli)]
        let signers = binaries.map { role, path in
            var signer = signature(path)
            signer.role = role
            return signer
        }
        let roles = Set((entries ?? []).map(\.role))
        var untrusted: Set<String> = []
        if install.daemonTrust?.satisfied == false { untrusted.insert("service") }
        for verdict in install.roleTrust where verdict.trust.satisfied == false { untrusted.insert(verdict.role) }
        for (role, path) in binaries where roles.contains(role) == false && FileManager.default.fileExists(atPath: path) {
            untrusted.insert(role)
        }
        var devSigners: [String: RepinSigner.Signature] = [:]
        for entry in entries ?? [] where entry.developmentCDHash != nil {
            if let path = entry.developmentPath { devSigners[path] = signature(path).signature }
        }
        let decision = TrustRepinRule.decide(
            entries: entries, signers: signers, untrusted: untrusted, devSigners: devSigners,
            manifestSHA256: RVDigest.sha256Hex(Array(data)))
        return DoctorMoreFacts.Repin(decision: decision, entries: entries, signers: signers, untrusted: untrusted)
    }

    /// The binary's signature: valid or not, ad-hoc, Developer ID (checked
    /// against the Developer ID requirement for its own identifier and
    /// team), hardened runtime and injection entitlements.
    static func signature(_ path: String) -> RepinSigner {
        var signer = RepinSigner(role: "", path: path, signature: .missing)
        guard FileManager.default.fileExists(atPath: path) else { return signer }
        let identity: PeerCodeIdentity
        do {
            identity = try MacOSPeerCodeVerifier.staticIdentity(ofPath: path)
        } catch PeerAuthenticationError.invalidCode(let status) where status == errSecCSUnsigned {
            signer.signature = .unsigned
            return signer
        } catch PeerAuthenticationError.codeLookup(let status) where status == errSecCSUnsigned {
            signer.signature = .unsigned
            return signer
        } catch {
            signer.signature = .invalid
            return signer
        }
        signer.hardenedRuntime = identity.hardenedRuntime
        signer.injectionFree = identity.injectionExceptions.isEmpty
        guard identity.isAdHoc == false, let team = identity.teamIdentifier else {
            signer.signature = .adHoc
            return signer
        }
        guard TrustRepinRule.safeIdentifier(identity.identifier), TrustRepinRule.safeTeam(team),
              satisfies(path, TrustRepinRule.requirement(identifier: identity.identifier, team: team))
        else {
            signer.signature = .notDeveloperID(identifier: identity.identifier, team: team)
            return signer
        }
        signer.signature = .developerID(identifier: identity.identifier, team: team, teamName: teamName(path))
        return signer
    }

    static func satisfies(_ path: String, _ text: String) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code, SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              let requirement
        else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess
    }

    /// `Bebop` from the leaf `Developer ID Application: Bebop (5V273URY46)`.
    static func teamName(_ path: String) -> String? {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any],
              let certificates = dictionary[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first,
              let summary = SecCertificateCopySubjectSummary(leaf) as String?
        else { return nil }
        return TrustRepinProbeWords.organization(fromSummary: summary)
    }
}
#endif

/// Pure parts of the signer probe, testable everywhere.
enum TrustRepinProbeWords {
    /// `Developer ID Application: Bebop (5V273URY46)` → `Bebop`.
    static func organization(fromSummary summary: String) -> String? {
        guard let colon = summary.range(of: ": ") else { return nil }
        var rest = summary[colon.upperBound...]
        if let open = rest.range(of: " (", options: .backwards) { rest = rest[..<open.lowerBound] }
        let name = rest.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : DisplayedText.field(name)
    }
}
