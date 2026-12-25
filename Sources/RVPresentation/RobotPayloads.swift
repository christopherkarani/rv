import RVDomain

/// Robot schema identifiers owned by Presentation.
public enum RobotSchema {
    public static let test = "rv.test.v1"
    public static let explain = "rv.explain.v1"
    public static let doctor = "rv.doctor.v1"
    public static let packs = "rv.packs.v1"
    public static let scanSessions = "rv.scan.sessions.v1"
}

/// `rv.test.v1` object. Keys stay stable.
public struct TestRobotPayload: Equatable, Sendable, Encodable {
    public var schema: String
    public var decision: String
    public var packID: String?
    public var ruleID: String?
    public var reason: String?
    /// `observe` when observe mode was read for a `decision` that is not
    /// an allow (absent under enforce, and for an allow).
    package var mode: String? = nil
    /// What the hook actually did, set with `mode`: `allow` (observe let
    /// the would-be `decision` run) or `deny` (observe stopped it too).
    /// Consumers read this field, never `mode` alone, to know whether the
    /// command ran.
    package var effective: String? = nil
    /// What the stop would do, in the stop card's plain words (the one
    /// look: never a pack file's shouting). Absent for an allow.
    package var harm: String? = nil
    /// Why rv could not finish, as `IndeterminateReason`'s raw value
    /// (`packageScriptUnresolved`): set for an indeterminate only, so a
    /// client can tell one unfinished check from another.
    package var reasonCode: String? = nil

    enum CodingKeys: String, CodingKey {
        case schema
        case decision
        case packID = "pack_id"
        case ruleID = "rule_id"
        case reason
        case reasonCode = "reason_code"
        case mode
        case effective
        case harm
    }
}

/// `rv.explain.v1` object projected from `ExplainViewModel`.
public struct ExplainRobotPayload: Equatable, Sendable, Encodable {
    public var schema: String
    public var decision: String
    public var packID: String?
    public var ruleID: String?
    public var reason: String?
    public var explanation: String?
    public var nextAction: String?
    /// `observe` when observe mode was read for a `decision` that is not
    /// an allow (absent under enforce, and for an allow).
    package var mode: String? = nil
    /// What the hook actually did, set with `mode`: `allow` (observe let
    /// the would-be `decision` run) or `deny` (observe stopped it too).
    /// Consumers read this field, never `mode` alone, to know whether the
    /// command ran.
    package var effective: String? = nil
    /// Typed rules that also match but did not decide; omitted when none.
    package var typedRules: [ExplainAlsoMatch]? = nil
    /// Packs that are off but would stop the command; omitted when none.
    package var offPacks: [ExplainOffPack]? = nil
    /// What the stop would do, in the stop card's plain words.
    package var harm: String? = nil
    /// `IndeterminateReason`'s raw value for an indeterminate, else absent.
    package var reasonCode: String? = nil

    enum CodingKeys: String, CodingKey {
        case schema
        case decision
        case packID = "pack_id"
        case ruleID = "rule_id"
        case reason
        case reasonCode = "reason_code"
        case explanation
        case nextAction = "next_action"
        case mode
        case effective
        case harm
        case typedRules = "typed_rules"
        case offPacks = "off_packs"
    }
}

/// `rv.doctor.v1` object. Field set matches the previous CLI private struct.
public struct DoctorRobotPayload: Equatable, Sendable, Encodable {
    public struct Service: Equatable, Sendable, Encodable {
        public var state: String
        public var protocolName: String
        public var serviceSemver: String?
        /// The core packs load locally. Not a hook fallback: hooks have
        /// none, and deny or ask whenever rvd does not answer.
        public var localPacksReady: Bool
        public var launchAgent: String
        public var warning: String?
        /// Installed-rvd trust verdict; omitted when not evaluated.
        public var trust: Trust?

        enum CodingKeys: String, CodingKey {
            case state
            case protocolName = "protocol"
            case serviceSemver = "service_semver"
            case localPacksReady = "local_packs_ready"
            case launchAgent = "launch_agent"
            case warning
            case trust
        }
    }

    /// `DoctorServiceTrust`; `reason` omitted when satisfied.
    public struct Trust: Equatable, Sendable, Encodable {
        public var source: String
        public var satisfied: Bool
        public var reason: String?
    }

    public struct Packs: Equatable, Sendable, Encodable {
        public var registry: String
        public var dayOneReady: Bool
        public var enabled: [String]
        public var extrasEnabled: [String]

        enum CodingKeys: String, CodingKey {
            case registry
            case dayOneReady = "day_one_ready"
            case enabled
            case extrasEnabled = "extras_enabled"
        }
    }

    /// Counts are omitted when not applicable; `stranded_images` also when unknown.
    public struct Leftovers: Equatable, Sendable, Encodable {
        public var applicable: Bool
        public var sessions: Int?
        public var strandedImages: Int?
        public var unattachedImageFiles: Int?
        /// Omitted when no folder is hidden.
        public var hiddenFolders: [String]?
        /// Folders rv set aside for a box that is gone; omitted when none.
        public var parkedFolders: [String]?

        enum CodingKeys: String, CodingKey {
            case applicable
            case sessions
            case strandedImages = "stranded_images"
            case unattachedImageFiles = "unattached_image_files"
            case hiddenFolders = "hidden_folders"
            case parkedFolders = "parked_folders"
        }
    }

    public var schema: String
    public var service: Service
    public var packs: Packs
    public var hosts: [String: String]
    public var config: String
    public var grade: String
    public var isHealthy: Bool
    public var leftovers: Leftovers?
    /// The box wall this machine gets (`wall`, `line`), when probed.
    public var box: Box? = nil
    /// Install problems with repair hints; omitted when there are none.
    public var problems: [Problem]?
    /// Proof calls through each wired agent's hook; omitted when none ran.
    public var proofs: [Proof]? = nil
    /// Agents rv wired before that it no longer finds; omitted when none.
    public var lostHooks: [String]? = nil

    /// One proof call (`HookProofResult`).
    public struct Proof: Equatable, Sendable, Encodable {
        public var host: String
        public var proved: Bool
        public var outcome: String
        public var ms: Int
        /// When the agent last asked rv about a call of its own (ISO 8601);
        /// null when it did not in the last 7 days, omitted when unknown.
        public var lastAsked: LastAsked?

        public enum LastAsked: Equatable, Sendable, Encodable {
            case at(String)
            case never

            public func encode(to encoder: Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case .at(let time): try container.encode(time)
                case .never: try container.encodeNil()
                }
            }
        }

        enum CodingKeys: String, CodingKey {
            case host, proved, outcome, ms
            case lastAsked = "last_asked"
        }
    }

    /// `DoctorBoxView`.
    public struct Box: Equatable, Sendable, Encodable {
        public var wall: String
        public var line: String
    }

    /// One install problem (`DoctorProblem`).
    public struct Problem: Equatable, Sendable, Encodable {
        public var id: String
        public var severity: String
        public var summary: String
        public var fix: String
        /// The glance row (`rvd`, `agents`, `rules`, `boxes`); set on a
        /// `DoctorMoreCheck` row only.
        public var row: String? = nil
        /// A check's `--details` line.
        public var detail: String? = nil
        /// Who says yes (`y`, `pw`, `you`, `info`).
        public var tier: String? = nil
    }

    enum CodingKeys: String, CodingKey {
        case schema
        case service
        case packs
        case hosts
        case config
        case grade
        case isHealthy = "ok"
        case leftovers
        case box
        case problems
        case proofs
        case lostHooks = "lost_hooks"
    }
}

/// One `rv.packs.v1` row (also the `packs info` robot object).
public struct PacksRobotRow: Equatable, Sendable, Encodable {
    public var id: String
    public var name: String
    public var category: String
    public var description: String
    public var isEnabled: Bool
    public var safePatternCount: Int
    public var destructivePatternCount: Int

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case category
        case description
        case isEnabled = "enabled"
        case safePatternCount = "safe_pattern_count"
        case destructivePatternCount = "destructive_pattern_count"
    }

    public init(
        id: PackID,
        name: String,
        category: String,
        description: String,
        isEnabled: Bool,
        safePatternCount: Int,
        destructivePatternCount: Int
    ) {
        self.id = id.rawValue
        self.name = name
        self.category = category
        self.description = description
        self.isEnabled = isEnabled
        self.safePatternCount = safePatternCount
        self.destructivePatternCount = destructivePatternCount
    }
}

/// `rv.packs.v1` list object.
public struct PacksRobotPayload: Equatable, Sendable, Encodable {
    public var schema: String
    public var packs: [PacksRobotRow]
    public var enabledCount: Int
    public var totalCount: Int

    enum CodingKeys: String, CodingKey {
        case schema
        case packs
        case enabledCount = "enabled_count"
        case totalCount = "total_count"
    }
}

/// `observed`: what observe mode did with a `result` that is not an allow;
/// adds `mode` / `effective` (`allow` when watched, `deny` when stopped).
public func testRobotPayload(from result: EvaluationResult, observed: ObserveOutcome? = nil) -> TestRobotPayload {
    var payload = baseTestRobotPayload(from: result)
    if let observed, result.decision != .allow {
        payload.mode = observeRobotMode
        payload.effective = observed.isStop ? observeRobotStoppedEffective : observeRobotEffective
    }
    return payload
}

private func baseTestRobotPayload(from result: EvaluationResult) -> TestRobotPayload {
    switch result.decision {
    case .allow:
        return TestRobotPayload(
            schema: RobotSchema.test,
            decision: "allow",
            packID: nil,
            ruleID: nil,
            reason: nil
        )
    case .deny(let deny):
        return TestRobotPayload(
            schema: RobotSchema.test,
            decision: "deny",
            packID: deny.ruleID.pack.rawValue,
            ruleID: deny.ruleID.rawValue,
            reason: factSentence(from: deny.reason)
        )
    case .indeterminate(let reason):
        var payload = TestRobotPayload(
            schema: RobotSchema.test,
            decision: "indeterminate",
            packID: nil,
            ruleID: nil,
            reason: indeterminateSentence(reason)
        )
        payload.reasonCode = reason.rawValue
        return payload
    }
}

/// Observe fields follow `model.observeNote`: set only when observe mode
/// was read for a decision that is not an allow (`effective` says whether
/// it ran).
public func explainRobotPayload(from model: ExplainViewModel) -> ExplainRobotPayload {
    let observed = model.observeNote != nil
    let effective = model.observeStopped ? observeRobotStoppedEffective : observeRobotEffective
    var reasonCode: String?
    if case .indeterminate(let reason) = model.decision { reasonCode = reason.rawValue }
    return ExplainRobotPayload(
        schema: RobotSchema.explain,
        decision: robotDecision(model.decision),
        packID: model.packID?.rawValue,
        ruleID: model.ruleID?.rawValue,
        reason: model.fact,
        explanation: model.explanation,
        nextAction: model.nextAction,
        mode: observed ? observeRobotMode : nil,
        effective: observed ? effective : nil,
        typedRules: model.alsoMatches.isEmpty ? nil : model.alsoMatches,
        offPacks: model.offPacks.isEmpty ? nil : model.offPacks,
        reasonCode: reasonCode
    )
}

public func doctorRobotPayload(from model: DoctorViewModel) -> DoctorRobotPayload {
    var payload = doctorRobotBase(from: model)
    payload.proofs = model.proofs.map { proofs in
        proofs.map { proof in
            .init(
                host: proof.host.rawValue, proved: proof.isProved, outcome: proof.outcome.rawValue,
                ms: proof.milliseconds,
                lastAsked: model.asked.map { asked in asked[proof.host].map { .at($0.iso) } ?? .never })
        }
    }
    let lost = model.lostHooks + model.strippedHooks
    payload.lostHooks = lost.isEmpty ? nil : lost.map(\.rawValue)
    return payload
}

private func doctorRobotBase(from model: DoctorViewModel) -> DoctorRobotPayload {
    DoctorRobotPayload(
        schema: RobotSchema.doctor,
        service: DoctorRobotPayload.Service(
            state: model.service.state.rawValue,
            protocolName: model.service.protocolName,
            serviceSemver: model.service.serviceSemver,
            localPacksReady: model.service.fallback == .ready,
            launchAgent: model.service.launchAgent.rawValue,
            warning: model.service.warning,
            trust: model.service.trust.map {
                DoctorRobotPayload.Trust(source: $0.source, satisfied: $0.satisfied, reason: $0.reason)
            }
        ),
        packs: DoctorRobotPayload.Packs(
            registry: model.packs.registry.rawValue,
            dayOneReady: model.packs.areDayOnePacksReady,
            enabled: model.packs.enabled.map(\.rawValue),
            extrasEnabled: model.packs.extrasEnabled.map(\.rawValue)
        ),
        hosts: Dictionary(
            uniqueKeysWithValues: model.hosts.map { ($0.host.rawValue, $0.state.rawValue) }
        ),
        config: model.config.rawValue,
        grade: model.grade.rawValue,
        isHealthy: model.isHealthy,
        leftovers: model.leftovers.map(doctorRobotLeftovers),
        box: model.box.map { DoctorRobotPayload.Box(wall: $0.wall, line: $0.line) },
        problems: doctorRobotProblems(model)
    )
}

/// Install problems that already say why rvd is not answering; with one of
/// these, a `service-<state>` row would report the same fault twice.
let doctorRvdFaultProblemIDs: Set<String> = ["rvd-missing", "rvd-startup-backoff"]

/// Every reason doctor fails, the service included: a script that reads
/// only `problems` must not miss an rvd that is down, skewed or missing.
private func doctorRobotProblems(_ model: DoctorViewModel) -> [DoctorRobotPayload.Problem]? {
    var problems = model.problems.map {
        DoctorRobotPayload.Problem(id: $0.id, severity: $0.severity.rawValue, summary: $0.summary, fix: $0.fix)
    }
    let faultAlreadyNamed = model.problems.contains { doctorRvdFaultProblemIDs.contains($0.id) }
    if model.service.state != .running, faultAlreadyNamed == false {
        problems.insert(
            DoctorRobotPayload.Problem(
                id: "service-\(model.service.state.rawValue)",
                severity: DoctorProblemSeverity.fail.rawValue,
                summary: model.service.warning ?? "rvd is \(model.service.state.rawValue); agent commands are refused",
                fix: model.service.fix ?? (model.service.state == .notInstalled ? "rv setup" : "rv service restart")
            ),
            at: 0
        )
    }
    problems += doctorRobotSetupProblems(model)
    for host in model.lostHooks + model.strippedHooks {
        problems.append(DoctorRobotPayload.Problem(
            id: "hook-lost", severity: DoctorProblemSeverity.fail.rawValue,
            summary: "\(DoctorProofWords.lost(host)) (\(host.rawValue))", fix: "rv setup"))
    }
    for proof in model.failedProofs {
        problems.append(DoctorRobotPayload.Problem(
            id: "hook-not-proved", severity: DoctorProblemSeverity.fail.rawValue,
            summary: "\(DoctorProofWords.didntStop(proof.host)): \(DoctorProofWords.detail(proof.outcome))",
            fix: "rv setup"))
    }
    problems += model.checks.map {
        DoctorRobotPayload.Problem(
            id: $0.id, severity: $0.severity.rawValue, summary: $0.what, fix: $0.fix ?? "",
            row: $0.row.rawValue, detail: $0.detail, tier: $0.tier.rawValue)
    }
    let stale = model.boxHelpers?.stale ?? []
    if stale.isEmpty == false {
        problems.append(DoctorRobotPayload.Problem(
            id: "box-helper-stale",
            severity: DoctorProblemSeverity.fail.rawValue,
            summary: "\(BoxHelperWords.stillRunning(stale.count)), so boxes can't open: "
                + BoxHelperWords.list(stale.map(\.label)),
            fix: "at a terminal, rv doctor stops them (files are kept)"
        ))
    }
    for finding in model.speed?.findings ?? [] {
        problems.append(DoctorRobotPayload.Problem(
            id: finding.id, severity: (finding.fail ? DoctorProblemSeverity.fail : .warn).rawValue,
            summary: ([finding.what] + finding.body).joined(separator: ": "),
            fix: finding.id == "rvd-two" || finding.id == "rvd-stale-socket"
                ? "at a terminal, rv doctor stops the extra rvd, removes the stale socket and restarts rvd"
                : "at a terminal, rv doctor restarts rvd and times it again; rv doctor --report saves a report"))
    }
    return problems.isEmpty ? nil : problems
}

/// Rules that didn't load, built-in rules that are off, and settings rv
/// can't read: each fails doctor.
private func doctorRobotSetupProblems(_ model: DoctorViewModel) -> [DoctorRobotPayload.Problem] {
    var problems: [DoctorRobotPayload.Problem] = []
    let off = model.packs.missingDayOne.map(\.rawValue).sorted()
    if model.rulesDidNotLoad {
        problems.append(DoctorRobotPayload.Problem(
            id: "rules-load", severity: DoctorProblemSeverity.fail.rawValue,
            summary: "rv's rules didn't load", fix: "reinstall rv"))
    } else if off.isEmpty == false {
        problems.append(DoctorRobotPayload.Problem(
            id: "rules-off", severity: DoctorProblemSeverity.fail.rawValue,
            summary: "built-in rules are off: \(off.joined(separator: ", "))",
            fix: "rv packs enable \(off.joined(separator: " "))"))
    }
    if model.config == .unreadable {
        problems.append(DoctorRobotPayload.Problem(
            id: "settings-unreadable", severity: DoctorProblemSeverity.fail.rawValue,
            summary: "rv can't read its settings: ~/.config/rv", fix: "chmod u+rwx ~/.config/rv"))
    }
    return problems
}

private func doctorRobotLeftovers(_ view: DoctorLeftoversView) -> DoctorRobotPayload.Leftovers {
    switch view {
    case .notApplicable:
        DoctorRobotPayload.Leftovers(applicable: false)
    case .summary(let summary):
        DoctorRobotPayload.Leftovers(
            applicable: true,
            sessions: summary.sessions,
            strandedImages: summary.strandedImages,
            unattachedImageFiles: summary.unattachedImageFiles,
            hiddenFolders: summary.hiddenFolders.isEmpty ? nil : summary.hiddenFolders,
            parkedFolders: summary.parked.isEmpty ? nil : summary.parked.map(\.path)
        )
    }
}

public func packsRobotPayload(
    rows: [PacksRobotRow],
    enabledCount: Int,
    totalCount: Int
) -> PacksRobotPayload {
    PacksRobotPayload(
        schema: RobotSchema.packs,
        packs: rows,
        enabledCount: enabledCount,
        totalCount: totalCount
    )
}

private func robotDecision(_ decision: Decision) -> String {
    switch decision {
    case .allow:
        "allow"
    case .deny:
        "deny"
    case .indeterminate:
        "indeterminate"
    }
}
