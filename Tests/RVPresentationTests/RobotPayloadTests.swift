import Foundation
import Testing
import RVDomain
import RVPresentation

private let resetHard = ShellCommand(rawValue: "git reset --hard")

private func denyResult() -> EvaluationResult {
    let rule = RuleID(pack: .coreGit, pattern: "reset-hard")
    return EvaluationResult(
        outcome: .deny(
            Deny(ruleID: rule, reason: "git reset --hard destroys uncommitted changes"),
            matched: nil
        )
    )
}

private func object(from payload: some Encodable) throws -> [String: Any] {
    let data = try JSONEncoder().encode(payload)
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
}

private let readyService = DoctorServiceView(
    state: .running,
    protocolName: "rv.ipc.v1",
    serviceSemver: "1.0.0" as String?,
    label: "dev.rv.evaluate",
    fallback: .ready,
    launchAgent: .loaded
)

@Test func testRobotPayload_schemaAndKeysStayStable() throws {
    let allow = try object(from: testRobotPayload(from: EvaluationResult(outcome: .plain)))
    #expect(allow["schema"] as? String == "rv.test.v1")
    #expect(allow["decision"] as? String == "allow")
    #expect(allow["reason"] == nil)
    #expect(allow.count == 2)

    let deny = try object(from: testRobotPayload(from: denyResult()))
    #expect(deny["schema"] as? String == "rv.test.v1")
    #expect(deny["decision"] as? String == "deny")
    #expect(deny["pack_id"] as? String == "core.git")
    #expect(deny["rule_id"] as? String == "core.git:reset-hard")
    #expect(deny["reason"] as? String == "git reset --hard destroys uncommitted changes")

    let incomplete = try object(
        from: testRobotPayload(from: EvaluationResult(outcome: .indeterminate(.commandTooLarge)))
    )
    #expect(incomplete["schema"] as? String == "rv.test.v1")
    #expect(incomplete["decision"] as? String == "indeterminate")
    #expect(incomplete["reason"] as? String == commandTooLargeSentence)
    #expect(incomplete["reason_code"] as? String == "commandTooLarge")
    #expect(deny["reason_code"] == nil)

    #expect(Set(deny.keys) == ["schema", "decision", "pack_id", "rule_id", "reason"])
}

@Test func explainRobotPayload_schemaIsNotTestSchema() throws {
    let model = explainViewModel(from: denyResult(), command: resetHard)
    let payload = explainRobotPayload(from: model)
    let json = try object(from: payload)

    #expect(payload.schema == "rv.explain.v1")
    #expect(payload.schema != "rv.test.v1")
    #expect(json["schema"] as? String == "rv.explain.v1")
    #expect(json["schema"] as? String != "rv.test.v1")
    #expect(json["decision"] as? String == "deny")
    #expect(json["pack_id"] as? String == "core.git")
    #expect(json["rule_id"] as? String == "core.git:reset-hard")
    #expect(json["reason"] as? String == model.fact)
}

@Test func packsRobotPayload_schemaAndCounts() throws {
    let payload = packsRobotPayload(
        rows: [
            PacksRobotRow(
                id: .coreGit,
                name: "Git",
                category: "core",
                description: "git",
                isEnabled: true,
                safePatternCount: 1,
                destructivePatternCount: 2
            )
        ],
        enabledCount: 3,
        totalCount: 95
    )
    let json = try object(from: payload)
    #expect(json["schema"] as? String == RobotSchema.packs)
    #expect(json["enabled_count"] as? Int == 3)
    #expect(json["total_count"] as? Int == 95)
}

@Test func explainRobotPayload_allowAndIncomplete() throws {
    let allow = try object(
        from: explainRobotPayload(
            from: explainViewModel(from: EvaluationResult(outcome: .plain), command: resetHard)
        )
    )
    #expect(allow["decision"] as? String == "allow")
    #expect(allow["next_action"] == nil)

    let incomplete = try object(
        from: explainRobotPayload(
            from: explainViewModel(
                from: EvaluationResult(outcome: .indeterminate(.commandTooLarge)),
                command: resetHard
            )
        )
    )
    #expect(incomplete["decision"] as? String == "indeterminate")
    #expect(incomplete["reason"] as? String == commandTooLargeSentence)
    #expect(incomplete["reason_code"] as? String == "commandTooLarge")
    #expect(allow["reason_code"] == nil)
}

/// `rv test --json` and `rv why --json` name which check rv could not
/// finish, in words and as a code.
@Test(arguments: [
    IndeterminateReason.packageScriptUnresolved, .unresolvedInvocation, .inlineProgramNeedsJudge,
    .corePacksUnavailable, .budgetExhausted, .selfProtection, .secretSearchUnfinished,
])
func robotPayloads_indeterminateCarryReasonCode(reason: IndeterminateReason) throws {
    let result = EvaluationResult(outcome: .indeterminate(reason))
    let test = try object(from: testRobotPayload(from: result))
    let why = try object(from: explainRobotPayload(from: explainViewModel(from: result, command: resetHard)))
    for json in [test, why] {
        #expect(json["reason_code"] as? String == reason.rawValue)
        #expect(json["reason"] as? String == indeterminateSentence(reason))
        #expect(json["reason"] as? String != incompleteEvalSentence)
    }
}

@Test func doctorRobotPayload_fieldSetUnchanged() throws {
    let model = DoctorViewModel(
        service: readyService,
        packs: DoctorPacksView(
            enabled: dayOnePackIDs + [PackID(unchecked: "core.network")],
            registry: .ready
        ),
        hosts: HookHost.setupSlotOrder.map { DoctorHostView(host: $0, state: .missing) },
        config: .readable
    )
    let json = try object(from: doctorRobotPayload(from: model))
    let service = try #require(json["service"] as? [String: Any])
    let packs = try #require(json["packs"] as? [String: Any])
    let hosts = try #require(json["hosts"] as? [String: Any])

    #expect(json["schema"] as? String == "rv.doctor.v1")
    #expect(json["grade"] as? String == "hook")
    #expect(json["ok"] as? Bool == true)
    #expect(json["config"] as? String == "readable")
    #expect(Set(json.keys) == ["schema", "service", "packs", "hosts", "config", "grade", "ok"])

    #expect(Set(service.keys) == [
        "state", "protocol", "service_semver", "local_packs_ready", "launch_agent",
    ])
    #expect(service["state"] as? String == "running")
    #expect(service["protocol"] as? String == "rv.ipc.v1")
    #expect(service["service_semver"] as? String == "1.0.0")
    #expect(service["local_packs_ready"] as? Bool == true)
    #expect(service["launch_agent"] as? String == "loaded")
    #expect(service["warning"] == nil)

    #expect(Set(packs.keys) == ["registry", "day_one_ready", "enabled", "extras_enabled"])
    #expect(packs["registry"] as? String == "ready")
    #expect(packs["day_one_ready"] as? Bool == true)
    #expect(packs["enabled"] as? [String] == (dayOnePackIDs + [PackID(unchecked: "core.network")]).map(\.rawValue).sorted())
    #expect(packs["extras_enabled"] as? [String] == ["core.network"])

    #expect(Set(hosts.keys) == ["grok", "pi", "opencode", "claude", "openclaw", "hermes", "codex", "cursor", "antigravity", "muse"])
    #expect(hosts["grok"] as? String == "missing")
    #expect(hosts["pi"] as? String == "missing")
    #expect(hosts["opencode"] as? String == "missing")
    #expect(hosts["claude"] as? String == "missing")
    #expect(hosts["openclaw"] as? String == "missing")
    #expect(hosts["hermes"] as? String == "missing")
    #expect(hosts["codex"] as? String == "missing")
    #expect(hosts["cursor"] as? String == "missing")
    #expect(hosts["muse"] as? String == "missing")
}

@Test func packsRobotPayload_fieldSetUnchanged() throws {
    let row = PacksRobotRow(
        id: .coreGit,
        name: "Core Git",
        category: "core",
        description: "git destruction",
        isEnabled: true,
        safePatternCount: 1,
        destructivePatternCount: 2
    )
    let json = try object(from: packsRobotPayload(rows: [row], enabledCount: 2, totalCount: 99))
    let packs = try #require(json["packs"] as? [[String: Any]])
    let encodedRow = try #require(packs.first)

    #expect(json["schema"] as? String == "rv.packs.v1")
    #expect(json["enabled_count"] as? Int == 2)
    #expect(json["total_count"] as? Int == 99)
    #expect(Set(json.keys) == ["schema", "packs", "enabled_count", "total_count"])
    #expect(Set(encodedRow.keys) == [
        "id", "name", "category", "description", "enabled",
        "safe_pattern_count", "destructive_pattern_count",
    ])
    #expect(encodedRow["id"] as? String == "core.git")
    #expect(encodedRow["safe_pattern_count"] as? Int == 1)
    #expect(encodedRow["destructive_pattern_count"] as? Int == 2)
}

@Test func doctorRobotPayload_leftoversAreOptionalAndCounted() throws {
    var model = DoctorViewModel(
        service: readyService,
        packs: DoctorPacksView(enabled: dayOnePackIDs, registry: .ready),
        hosts: [],
        config: .readable
    )
    #expect(try object(from: doctorRobotPayload(from: model))["leftovers"] == nil)

    model.leftovers = .summary(DoctorLeftoversSummary(sessions: 1, strandedImages: nil, unattachedImageFiles: 4))
    let found = try #require(try object(from: doctorRobotPayload(from: model))["leftovers"] as? [String: Any])
    #expect(found["applicable"] as? Bool == true)
    #expect(found["sessions"] as? Int == 1)
    #expect(found["stranded_images"] == nil)
    #expect(found["unattached_image_files"] as? Int == 4)
    #expect(found["hidden_folders"] == nil)

    model.leftovers = .summary(DoctorLeftoversSummary(
        sessions: 0, strandedImages: 1, unattachedImageFiles: 0, hiddenFolders: ["/Users/chris/code/rv"]))
    let hidden = try #require(try object(from: doctorRobotPayload(from: model))["leftovers"] as? [String: Any])
    #expect(hidden["hidden_folders"] as? [String] == ["/Users/chris/code/rv"])

    model.leftovers = .notApplicable
    let linux = try #require(try object(from: doctorRobotPayload(from: model))["leftovers"] as? [String: Any])
    #expect(Set(linux.keys) == ["applicable"])
    #expect(linux["applicable"] as? Bool == false)
}

@Test func doctorRobotPayload_downServiceIsOneProblemNotTwo() throws {
    var down = readyService
    down.state = .down
    var model = DoctorViewModel(
        service: down,
        packs: DoctorPacksView(enabled: dayOnePackIDs, registry: .ready),
        hosts: [],
        config: .readable
    )
    func ids() throws -> [String] {
        let problems = try object(from: doctorRobotPayload(from: model))["problems"] as? [[String: Any]] ?? []
        return problems.compactMap { $0["id"] as? String }
    }
    // Nothing else names the fault: the service row says rvd is down.
    #expect(try ids() == ["service-down"])
    // A problem that already says why rvd is not answering is not repeated.
    for id in ["rvd-missing", "rvd-startup-backoff"] {
        model.problems = [DoctorProblem(id: id, severity: .fail, summary: "s", fix: "f")]
        #expect(try ids() == [id], "\(id)")
    }
    // Any other problem keeps the service row, first.
    model.problems = [DoctorProblem(id: "config-dir", severity: .warn, summary: "s", fix: "f")]
    #expect(try ids() == ["service-down", "config-dir"])
}

@Test func doctorRobotPayload_boxIsOptional() throws {
    var model = DoctorViewModel(
        service: readyService,
        packs: DoctorPacksView(enabled: dayOnePackIDs, registry: .ready),
        hosts: [],
        config: .readable
    )
    #expect(try object(from: doctorRobotPayload(from: model))["box"] == nil)

    model.box = DoctorBoxView(wall: "none", line: "can't box here: no KVM and no Landlock")
    let box = try #require(try object(from: doctorRobotPayload(from: model))["box"] as? [String: Any])
    #expect(box["wall"] as? String == "none")
    #expect(box["line"] as? String == "can't box here: no KVM and no Landlock")
    #expect(model.isHealthy == DoctorViewModel(
        service: readyService, packs: DoctorPacksView(enabled: dayOnePackIDs, registry: .ready), hosts: [],
        config: .readable).isHealthy)
}
