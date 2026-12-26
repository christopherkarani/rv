import Foundation
import RVDomain
import RVPolicy
import RVPresentation
import RVService
import RVTheme
import RVTUI

public enum CLIKind: Equatable, Sendable {
    /// `rv test`: the card.
    case test
    /// `rv test --explain`: the full frame.
    case testExplain
    /// `rv why`: the card.
    case explain
    /// `rv why … --all`: the full frame.
    case explainAll

    var exitsZeroOnDeny: Bool { self == .explain || self == .explainAll }
    var usesExplainFrame: Bool { self == .testExplain || self == .explainAll }
    var isExplain: Bool { self == .explain || self == .explainAll }
}

public struct CLIResult: Equatable, Sendable {
    public var stdout: String
    public var exitCode: Int32

    public init(stdout: String, exitCode: Int32) {
        self.stdout = stdout
        self.exitCode = exitCode
    }
}

public enum CommandRun {
    public static func evaluateCommand(
        _ raw: String,
        cwd: String,
        store: AllowOnceStore,
        now: Date = Date(),
        home: HomeDirectory? = HomeDirectory.process()
    ) async -> EvaluationResult {
        await evaluateCommand(
            raw,
            cwd: WorkingDirectory(validating: cwd),
            store: store,
            now: now,
            home: home
        )
    }

    public static func evaluateCommand(
        _ raw: String,
        cwd: WorkingDirectory?,
        store: AllowOnceStore,
        now: Date = Date(),
        home: HomeDirectory? = HomeDirectory.process()
    ) async -> EvaluationResult {
        await LiveEvaluateWorld(home: home, store: store, clock: { now }).peek(
            command: ShellCommand(rawValue: raw),
            cwd: cwd
        )
    }

    public static func evaluateCommand(
        _ raw: String,
        cwd: String,
        allowOnceDirectory: URL,
        now: Date = Date(),
        home: HomeDirectory? = HomeDirectory.process()
    ) async -> EvaluationResult {
        await evaluateCommand(
            raw,
            cwd: WorkingDirectory(validating: cwd),
            store: AllowOnceStore(baseDirectory: allowOnceDirectory),
            now: now,
            home: home
        )
    }

    public static func evaluateCommand(
        _ raw: String,
        cwd: WorkingDirectory?,
        allowOnceDirectory: URL,
        now: Date = Date(),
        home: HomeDirectory? = HomeDirectory.process()
    ) async -> EvaluationResult {
        await evaluateCommand(
            raw,
            cwd: cwd,
            store: AllowOnceStore(baseDirectory: allowOnceDirectory),
            now: now,
            home: home
        )
    }

    public static func run(
        kind: CLIKind,
        command raw: String,
        probe: ThemeProbe,
        requested: RequestedMode,
        cwd: String,
        store: AllowOnceStore,
        now: Date = Date(),
        home: HomeDirectory? = HomeDirectory.process()
    ) async throws -> CLIResult {
        try await run(
            kind: kind,
            command: raw,
            probe: probe,
            requested: requested,
            cwd: WorkingDirectory(validating: cwd),
            store: store,
            now: now,
            home: home
        )
    }

    public static func run(
        kind: CLIKind,
        command raw: String,
        probe: ThemeProbe,
        requested: RequestedMode,
        cwd: WorkingDirectory?,
        store: AllowOnceStore,
        now: Date = Date(),
        home: HomeDirectory? = HomeDirectory.process()
    ) async throws -> CLIResult {
        let started = ContinuousClock.now
        let verdict = await LiveEvaluateWorld(home: home, store: store, clock: { now }).peekVerdict(
            command: ShellCommand(rawValue: raw),
            cwd: cwd
        )
        let took = started.duration(to: .now)
        let elapsed = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
        let alsoMatches = kind.isExplain
            ? ExplainTypedRules.matches(result: verdict.shown, command: ShellCommand(rawValue: raw), cwd: cwd, home: home)
            : []
        let offPacks = kind.isExplain
            ? ExplainOffPacks.hits(result: verdict.shown, command: ShellCommand(rawValue: raw), home: home)
            : []
        return try render(
            kind: kind,
            verdict: verdict,
            command: ShellCommand(rawValue: raw),
            probe: probe,
            requested: requested,
            alsoMatches: alsoMatches,
            offPacks: offPacks,
            cwd: cwd,
            elapsed: elapsed
        )
    }

    public static func run(
        kind: CLIKind,
        command raw: String,
        probe: ThemeProbe,
        requested: RequestedMode,
        cwd: String,
        allowOnceDirectory: URL,
        now: Date = Date(),
        home: HomeDirectory? = HomeDirectory.process()
    ) async throws -> CLIResult {
        try await run(
            kind: kind,
            command: raw,
            probe: probe,
            requested: requested,
            cwd: WorkingDirectory(validating: cwd),
            store: AllowOnceStore(baseDirectory: allowOnceDirectory),
            now: now,
            home: home
        )
    }

    public static func run(
        kind: CLIKind,
        command raw: String,
        probe: ThemeProbe,
        requested: RequestedMode,
        cwd: WorkingDirectory?,
        allowOnceDirectory: URL,
        now: Date = Date(),
        home: HomeDirectory? = HomeDirectory.process()
    ) async throws -> CLIResult {
        try await run(
            kind: kind,
            command: raw,
            probe: probe,
            requested: requested,
            cwd: cwd,
            store: AllowOnceStore(baseDirectory: allowOnceDirectory),
            now: now,
            home: home
        )
    }

    public static func render(
        kind: CLIKind,
        result: EvaluationResult,
        command: ShellCommand,
        probe: ThemeProbe,
        requested: RequestedMode
    ) throws -> CLIResult {
        try render(
            kind: kind,
            verdict: GatedVerdict(result: result),
            command: command,
            probe: probe,
            requested: requested
        )
    }

    /// Renders the verdict enforce would reach: under observe that is the
    /// would-be verdict (exit code included), and when observe let it run
    /// the output says so.
    package static func render(
        kind: CLIKind,
        verdict: GatedVerdict,
        command: ShellCommand,
        probe: ThemeProbe,
        requested: RequestedMode,
        alsoMatches: [ExplainAlsoMatch] = [],
        offPacks: [ExplainOffPack] = [],
        cwd: WorkingDirectory? = nil,
        elapsed: Double? = nil
    ) throws -> CLIResult {
        let result = verdict.shown
        // Watched: enforce's authorization of the would-be verdict, as the
        // observed denial row records it, when observe changed the outcome.
        // Stopped: observe was read but its floor kept the verdict. nil
        // under enforce, or for an allow.
        let authorization: ObserveOutcome?
        if verdict.stoppedInEveryMode {
            authorization = .stopped
        } else if verdict.stoppedInObserve {
            authorization = .stoppedInObserve
        } else if verdict.observeOverrode, let wouldBe = verdict.wouldBe {
            authorization = .watched(wouldBe.authorization)
        } else {
            authorization = nil
        }
        let mode = OutputMode(probe: probe, requested: requested)
        let palette = probe.palette(mode: mode)
        let exitCode: Int32 = kind.exitsZeroOnDeny || result.decision == .allow ? 0 : 1

        if mode == .robot {
            return try robotResult(
                kind: kind, result: result, observed: authorization, command: command, exitCode: exitCode,
                alsoMatches: alsoMatches, offPacks: offPacks
            )
        }

        guard kind.usesExplainFrame else {
            let lines = WhyCard.render(
                result: result, observed: authorization, command: command, cwd: cwd, elapsed: elapsed,
                palette: palette,
                word: kind.isExplain ? CommandVocabulary.Alias.why.rawValue : CommandVocabulary.Command.test.rawValue,
                width: probe.stdoutIsTTY ? terminalColumns(isTerminal: true) : 80, offPacks: offPacks)
            return CLIResult(stdout: PrettyWriter.join(lines), exitCode: exitCode)
        }
        var explain = explainViewModel(
            from: result,
            command: command,
            normalized: result.matchingView.rawValue,
            observed: authorization
        )
        // The person's own rules that also match, which a pack deny hides.
        explain.alsoMatches = alsoMatches
        explain.offPacks = offPacks
        let lines = ExplainRenderer().render(explain, palette: palette)
        return CLIResult(stdout: PrettyWriter.join(lines), exitCode: exitCode)
    }

    private static func robotResult(
        kind: CLIKind,
        result: EvaluationResult,
        observed: ObserveOutcome?,
        command: ShellCommand,
        exitCode: Int32,
        alsoMatches: [ExplainAlsoMatch],
        offPacks: [ExplainOffPack]
    ) throws -> CLIResult {
        // Schema follows the CLI verb, not pretty-frame choice: only `rv explain`
        // emits `rv.explain.v1`. `rv test` / `rv test --explain` keep `rv.test.v1`.
        let text: String
        switch kind {
        case .explain, .explainAll:
            var model = explainViewModel(
                from: result,
                command: command,
                normalized: result.matchingView.rawValue,
                observed: observed
            )
            model.alsoMatches = alsoMatches
            model.offPacks = offPacks
            var payload = explainRobotPayload(from: model)
            payload.harm = Self.plainHarm(payload.ruleID, decision: payload.decision)
            text = try RobotDocument.explain(payload).render()
        case .test, .testExplain:
            var payload = testRobotPayload(from: result, observed: observed)
            payload.harm = Self.plainHarm(payload.ruleID, decision: payload.decision)
            text = try RobotDocument.test(payload).render()
        }
        return CLIResult(stdout: text + "\n", exitCode: exitCode)
    }
}

extension CommandRun {
    /// The stop card's harm words for `rule` (nil for an allow).
    static func plainHarm(_ rule: String?, decision: String) -> String? {
        guard decision != "allow", let rule, let id = RuleID(rawValue: rule) else { return nil }
        return StatusRun.statusHarm(id)
    }
}
