import Foundation
import RVDomain
import RVPresentation

/// What the rest of doctor's checks read from the machine
/// (`DoctorMoreProbes` fills it live). Nil fields were not probed here.
struct DoctorMoreFacts: Equatable {
    /// The admin trust manifest against this rv's signatures (macOS, with a manifest).
    struct Repin: Equatable {
        var decision: RepinDecision
        var entries: [RepinEntry]?
        var signers: [RepinSigner]
        var untrusted: Set<String>
    }

    /// RVApprovals.app, the MCP approvals custodian (macOS, when installed).
    struct Approvals: Equatable {
        var signature: RepinSigner.Signature
        /// Is `dev.rv.mcp-custodian` loaded? Nil when not observed.
        var agentLoaded: Bool?
        /// This rv itself is a Developer ID release.
        var releaseBuild: Bool
    }

    /// What the Linux micro-VM needs from this Mac.
    struct MicroVM: Equatable {
        var appleSilicon: Bool
        var macOSMajor: Int
        /// `kern.hv_support`; nil when it could not be read.
        var virtualizationAllowed: Bool?
        var freeBytes: UInt64?
        /// Box image files nothing has attached (`rv box tidy` can clear them).
        var unattachedImageFiles: Int
    }

    /// What rv's box needs from this Linux machine.
    struct LinuxBox: Equatable {
        /// Why the VM can't start; nil when it can.
        var blocked: String?
        /// The lighter box can, when the owner says yes to it (`BoxLighter`).
        var lighter = false
        /// The step that would change it, when there is one.
        var fix: String?
        var freeBytes: UInt64?
    }

    /// rv's agent image against this rv.
    struct AgentImage: Equatable {
        var version: String
        var reference: String
        /// A release pinned its digest: there is something to download.
        var published: Bool
        /// Prepared for this rv; nil when the check did not finish.
        var ready: Bool?
    }

    /// A login rv holds that the provider will refuse.
    struct ExpiredLogin: Equatable {
        /// `Codex's sign-in`, `Your Gemini key`.
        var name: String
        /// `rv auth <provider> login`.
        var provider: String
    }

    /// Which `rv` the person's shell runs.
    struct PathOrder: Equatable {
        var first: String
        var installed: String
        /// `~/.zshrc:12`, when a shell file plainly puts `first` first.
        var rcLine: String?
    }

    /// OpenCode and rv's plugin for it.
    struct OpenCode: Equatable {
        var version: String
        /// The plugin has the OpenCode 2 shape (a default export).
        var pluginLoadsInV2: Bool
    }

    /// The judge pool, when `judge.mode` is on.
    struct Judge: Equatable {
        var poolLoaded: Bool?
        /// rvd's own judge-pool warning.
        var poolWarning: String?
        var modelInstalled: Bool
        /// The pool's launch agent and rv-judge are installed, so launchd can restart it.
        var canRestart: Bool
    }

    /// rvd's installed launch agent (`dev.rv.evaluate.plist`), when present.
    struct RvdLaunchAgent: Equatable {
        /// Its `ProcessType`; nil when the key is missing.
        var processType: String?
    }

    var repin: Repin?
    var rvdLaunchAgent: RvdLaunchAgent?
    var approvals: Approvals?
    var microVM: MicroVM?
    var linuxBox: LinuxBox?
    var agentImage: AgentImage?
    var logins: [ExpiredLogin] = []
    var tokenFiles: TokenFiles?
    var path: PathOrder?
    var openCode: OpenCode?
    var judge: Judge?
}

/// The classifiers: facts in, `DoctorMoreCheck`s out. Pure.
enum DoctorMoreChecks {
    /// Free disk a box needs.
    static let minimumFreeBytes: UInt64 = 10_000_000_000

    static func checks(_ facts: DoctorMoreFacts, paths: OwnedPaths, minimumMacOS: Int) -> [DoctorMoreCheck] {
        [
            facts.repin.flatMap { repin($0, paths: paths) },
            facts.rvdLaunchAgent.flatMap { rvdThrottled($0, paths: paths) },
            facts.path.map(pathOrder),
            facts.openCode.flatMap(openCode),
            facts.judge.flatMap(judge),
            facts.approvals.flatMap(approvals),
            facts.microVM.flatMap { microVMHost($0, minimumMacOS: minimumMacOS) },
            facts.microVM.flatMap(microVMDisk),
            facts.linuxBox.flatMap(linuxBox),
            facts.agentImage.flatMap { agentImage($0, on: facts.linuxBox == nil ? .mac : .linux) },
            facts.tokenFiles.map(tokenFiles),
        ].compactMap { $0 } + facts.logins.map(login)
    }

    // MARK: - Trust pin

    static func repin(_ facts: DoctorMoreFacts.Repin, paths: OwnedPaths) -> DoctorMoreCheck? {
        if case .notNeeded = facts.decision { return nil }
        let hooks = facts.untrusted.contains("service")
        var body = facts.untrusted.sorted { order($0) < order($1) }.map { role in
            "pinned for \(TrustRepinRule.componentName(role)): " + pinned(role, entries: facts.entries)
        }
        let rvd = facts.signers.first { $0.role == "service" } ?? facts.signers.first
        body.append("this rv: " + (rvd.map { describe($0.signature) } ?? "not installed"))
        var check = DoctorMoreCheck(
            id: "trust-pin", row: hooks ? .rvd : .boxes, severity: .fail,
            what: "This Mac trusts a different rv build", body: body,
            detail: "\(DoctorInstallChecks.trustManifestPath) against the signatures of rv, rvd and the box helper",
            rowNote: hooks ? "hooks don't trust it" : "the pin doesn't trust this rv",
            tier: .password,
            supersedes: ["daemon-trust", "peer-trust-role-unsatisfied-workspaceHost",
                         "peer-trust-role-unsatisfied-cli", "peer-trust-workspace-roles-missing"])
        switch facts.decision {
        case .notNeeded:
            return nil
        case .offer(let repin):
            check.action = .repin(repin)
        case .refuse(let refusal):
            check.body.append("rv won't pin it: \(refusal.words). It only pins a build signed by the team this Mac already trusts.")
            check.fix = TrustRepinRule.signingLine(paths: paths)
            check.tier = .you
        }
        return check
    }

    // MARK: - rvd launch agent

    /// rvd's plist without `ProcessType` Interactive: launchd throttles
    /// rvd under load and 30 ms checks take seconds (11 Dec outage).
    static func rvdThrottled(_ facts: DoctorMoreFacts.RvdLaunchAgent, paths: OwnedPaths) -> DoctorMoreCheck? {
        guard facts.processType != "Interactive" else { return nil }
        let found = facts.processType.map { "ProcessType \($0)" } ?? "no ProcessType"
        return DoctorMoreCheck(
            id: "rvd-throttled", row: .rvd, severity: .warn, what: "macOS may slow rvd down under load",
            body: ["rvd's launch agent has \(found), so launchd can throttle it and checks wait seconds.",
                   "rv setup writes it again with ProcessType Interactive and reloads rvd."],
            detail: "\(paths.launchAgent): \(found)", rowNote: "can be throttled",
            fix: "\(CommandVocabulary.program) setup", fixIsCommand: true, tier: .you)
    }

    static func order(_ role: String) -> Int { TrustRepinRule.roles.firstIndex(of: role) ?? 9 }

    /// What the manifest pins for `role`, in words.
    static func pinned(_ role: String, entries: [RepinEntry]?) -> String {
        guard let entries else { return "unreadable" }
        guard let entry = entries.first(where: { $0.role == role }) else { return "nothing" }
        if let hash = entry.developmentCDHash { return "a development build (cdhash \(hash.prefix(4))…)" }
        return "Developer ID \(entry.fields["requiredIdentifier"] ?? "?") (\(entry.team ?? "?"))"
    }

    static func describe(_ signature: RepinSigner.Signature) -> String {
        switch signature {
        case .missing: "not installed"
        case .unsigned: "not signed"
        case .invalid: "signed, but the signature does not verify"
        case .adHoc: "a development build (ad-hoc signed)"
        case .notDeveloperID(_, let team): "signed by team \(team), not with Developer ID"
        case .developerID(_, let team, let name):
            "Developer ID, \(name.map { "\($0) (\(team))" } ?? team), signature valid"
        }
    }

    // MARK: - Agents

    static func pathOrder(_ facts: DoctorMoreFacts.PathOrder) -> DoctorMoreCheck {
        var body = ["Your shell runs \(facts.first), not \(facts.installed)."]
        if let rc = facts.rcLine { body.append("\(rc) puts it first.") }
        let installedDir = (facts.installed as NSString).deletingLastPathComponent
        return DoctorMoreCheck(
            id: "path-order", row: .agents, severity: .warn, what: "Another rv comes first on PATH", body: body,
            detail: "the first rv on PATH is \(facts.first)", rowNote: "another rv first on PATH",
            fix: "put \(installedDir) before \((facts.first as NSString).deletingLastPathComponent) in PATH, "
                + "or remove \(facts.first)",
            tier: .you)
    }

    static func openCode(_ facts: DoctorMoreFacts.OpenCode) -> DoctorMoreCheck? {
        guard facts.pluginLoadsInV2 == false,
              let major = Int(facts.version.split(separator: ".").first ?? ""), major >= 2
        else { return nil }
        return DoctorMoreCheck(
            id: "opencode-plugin", row: .agents, severity: .fail, what: "OpenCode 2 can't load rv's plugin",
            body: ["OpenCode \(facts.version) skips rv's plugin, so its commands run without rv.",
                   "rv's plugin for OpenCode 2 isn't released yet; this rv has no installer for it."],
            detail: "OpenCode \(facts.version) and an rv plugin without the OpenCode 2 shape",
            rowNote: "OpenCode unguarded", fix: "until rv ships it, use OpenCode 1", tier: .info)
    }

    // MARK: - Rules

    static func judge(_ facts: DoctorMoreFacts.Judge) -> DoctorMoreCheck? {
        let supersedes: Set<String> = ["judge-agent", "judge-pool"]
        if facts.modelInstalled == false {
            return DoctorMoreCheck(
                id: "judge-model", row: .rules, severity: .warn, what: "Judge is on but its model is missing",
                body: ["Judged calls go to review until it is back."],
                detail: "judge on; no judge bundle where rvd looks", rowNote: "judge not answering",
                fix: SetupRun.reinstallHint, tier: .you, supersedes: supersedes)
        }
        guard facts.poolLoaded == false || facts.poolWarning != nil else { return nil }
        let why = facts.poolLoaded == false ? "the judge pool isn't running" : (facts.poolWarning ?? "")
        var check = DoctorMoreCheck(
            id: "judge-pool", row: .rules, severity: .warn, what: "Judge is on but not answering",
            body: ["Judged calls go to review until it answers."],
            detail: "judge on; \(why)", rowNote: "judge not answering", tier: .oneYes, supersedes: supersedes)
        if facts.canRestart {
            check.action = .restartJudge
        } else {
            check.fix = "rv setup"
            check.tier = .you
        }
        return check
    }

    // MARK: - Boxes

    static func approvals(_ facts: DoctorMoreFacts.Approvals) -> DoctorMoreCheck? {
        let detail = "RVApprovals.app's signature and its launch agent"
        switch facts.signature {
        case .developerID, .notDeveloperID:
            guard facts.agentLoaded == false else { return nil }
            return DoctorMoreCheck(
                id: "approvals-unavailable", row: .boxes, severity: .warn, what: "RVApprovals isn't running",
                body: ["MCP approvals fail until it is."], detail: detail + ": not loaded",
                rowNote: "approvals off", tier: .oneYes, action: .reloadCustodian)
        case .missing, .unsigned, .invalid, .adHoc:
            return DoctorMoreCheck(
                id: "approvals-unsigned", row: .boxes, severity: .warn, what: "RVApprovals isn't signed",
                body: ["macOS won't give it its keychain item, so MCP approvals are off."],
                detail: detail + ": " + describe(facts.signature), rowNote: "approvals off",
                fix: facts.releaseBuild
                    ? SetupRun.reinstallHint
                    : "RV_CUSTODIAN_PROVISIONING_PROFILE=<profile> Scripts/sign-macos.sh <stage>",
                fixIsCommand: facts.releaseBuild == false, tier: .you,
                supersedes: ["peer-trust-role-unsatisfied-mcpCustodian"])
        }
    }

    static func microVMHost(_ facts: DoctorMoreFacts.MicroVM, minimumMacOS: Int) -> DoctorMoreCheck? {
        let why: String
        if facts.appleSilicon == false {
            why = "The micro-VM needs Apple silicon."
        } else if facts.macOSMajor < minimumMacOS {
            why = "The micro-VM needs macOS \(minimumMacOS) or later; this Mac runs macOS \(facts.macOSMajor)."
        } else if facts.virtualizationAllowed == false {
            why = "Virtualization isn't allowed here (a VM without nested virtualization, or a policy turned it off)."
        } else {
            return nil
        }
        return DoctorMoreCheck(
            id: "microvm-host", row: .boxes, severity: .warn, what: "This Mac can't run micro-VMs",
            body: [why + " Boxes use the cage instead."],
            detail: "Apple silicon, macOS \(minimumMacOS)+, virtualization allowed", rowNote: "no micro-VM",
            tier: .info)
    }

    /// The first thing that keeps a box from starting on Linux.
    static func linuxBox(_ facts: DoctorMoreFacts.LinuxBox) -> DoctorMoreCheck? {
        guard let why = facts.blocked else { return disk(free: facts.freeBytes, oldImageFiles: 0, on: .linux) }
        return DoctorMoreCheck(
            id: "microvm-host", row: .boxes, severity: .warn,
            what: "\(BoxHost.linux.thisFirst) can't run rv's \(facts.lighter ? "full box" : "box")",
            body: facts.lighter
                ? [
                    "The full box can't start here: \(why).",
                    "A lighter box can, which shares this machine's kernel. rv asks you before each one.",
                ]
                : ["No box can start here: \(why)."],
            detail: "KVM, the kernel's limits and rv-microvm: \(why)",
            rowNote: facts.lighter ? "lighter box only" : "can't start here",
            fix: facts.fix, tier: facts.fix == nil ? .info : .you)
    }

    static func microVMDisk(_ facts: DoctorMoreFacts.MicroVM) -> DoctorMoreCheck? {
        disk(free: facts.freeBytes, oldImageFiles: facts.unattachedImageFiles, on: .mac)
    }

    private static func disk(free: UInt64?, oldImageFiles: Int, on host: BoxHost) -> DoctorMoreCheck? {
        guard let free, free < minimumFreeBytes else { return nil }
        let shown = "\(BoxDiskWords.bytes(free)) is free; a box needs \(BoxDiskWords.bytes(minimumFreeBytes))."
        var check = DoctorMoreCheck(
            id: "microvm-disk", row: .boxes, severity: .warn, what: "\(host.thisFirst) is low on disk for a box",
            body: [shown], detail: "free disk: \(BoxDiskWords.bytes(free))", rowNote: "low disk", tier: .info)
        if oldImageFiles > 0 {
            check.action = .tidyImageFiles(count: oldImageFiles)
            check.tier = .oneYes
            check.body.append("Old box image files nothing has attached can go; attached ones stay.")
        } else {
            check.fix = "free some disk space"
        }
        return check
    }

    static func agentImage(_ facts: DoctorMoreFacts.AgentImage, on host: BoxHost = .mac) -> DoctorMoreCheck? {
        guard facts.ready == false else { return nil }
        var check = DoctorMoreCheck(
            id: "agent-image", row: .boxes, severity: .warn,
            what: "The agent image for this rv isn't on \(host.this)",
            body: ["rv \(ProductVersion.semver) boots agent image \(facts.version); it is missing or older."],
            detail: "\(facts.reference): not prepared", rowNote: "agent image missing", tier: .oneYes)
        if facts.published {
            check.action = .prepareAgentImage(reference: facts.reference, version: facts.version)
        } else {
            let folder = "/tmp/rv-agent-image"
            check.body.append("No agent image \(facts.version) has been published yet, so there is nothing to download. Build it here:")
            let build = host == .mac ? "build.sh --oci arm64" : "build-linux.sh"
            check.fix = "Packages/rv-microvm/image/\(build) \(folder) && "
                + "rv-microvm prepare --image \(facts.reference) --load \(folder)"
            check.fixIsCommand = true
            check.tier = .you
        }
        return check
    }

    static func login(_ login: DoctorMoreFacts.ExpiredLogin) -> DoctorMoreCheck {
        DoctorMoreCheck(
            id: "login-expired-\(login.provider)", row: .boxes, severity: .warn, what: "\(login.name) expired",
            body: ["Boxed agents can't use it until you sign in again."],
            detail: "\(login.name): rejected or past its expiry", rowNote: "a login expired",
            fix: "\(CommandVocabulary.program) auth \(login.provider) login", fixIsCommand: true, tier: .you)
    }
}

/// `950 MB`, `6.2 GB` (`BoxPreflight.bytes`'s units).
enum BoxDiskWords {
    static func bytes(_ value: UInt64) -> String {
        let units: [(UInt64, String)] = [(1_000_000_000_000, "TB"), (1_000_000_000, "GB"), (1_000_000, "MB"), (1_000, "KB")]
        for (scale, unit) in units where value >= scale {
            let amount = Double(value) / Double(scale)
            return amount < 10 ? "\(String(format: "%.1f", amount)) \(unit)" : "\(Int(amount.rounded())) \(unit)"
        }
        return "\(value) B"
    }
}
