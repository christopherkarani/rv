import Foundation
import RVDomain
import RVEngine
import RVPacks

/// Failures loading packs for session-scan classify.
public enum ScanClassifyError: Error, Sendable, Equatable {
    case packsUnavailable
}

/// Warmed pack world: `PackRegistry` snapshots + `ICUPatternEngine` → deny-only
/// findings via the evaluation door (`evaluateWithSemantics`). Nil event cwd is
/// **unprobed** filesystem: pack deny stays the floor, unwrap-limited still
/// tightens, unresolved-path does not tighten an allow. Non-nil cwd injects a
/// **probed** lexical filesystem context (catalog `.dayOne`, empty facts).
/// Repository root stays nil unless it can be derived without `FileManager` —
/// probed unknown writes stay fail-closed. Git stays **unprobed** (no HEAD).
/// No Policy gate, grant spend, or history.
public struct ScanClassify: Sendable {
    public let enabledPacks: [PackID]

    private let snapshots: [PackSnapshot]
    private let compiled: CompiledPacks<ICUCompiledPattern>
    private let engine: ICUPatternEngine

    public init(
        enabledPacks: [PackID] = dayOnePackIDs,
        snapshots: [PackSnapshot]? = nil
    ) throws {
        let loaded: [PackSnapshot]
        if let snapshots {
            loaded = snapshots
        } else if let all = try? PackRegistry.loadAll(), all.isEmpty == false {
            loaded = all
        } else if let dayOne = try? PackRegistry.loadDayOne(), dayOne.isEmpty == false {
            loaded = dayOne
        } else {
            throw ScanClassifyError.packsUnavailable
        }

        let enabled = Set(enabledPacks)
        let toCompile = loaded.filter { enabled.contains($0.id) }
        let engine = ICUPatternEngine()
        let compiled: CompiledPacks<ICUCompiledPattern>
        do {
            compiled = try CompiledPacks.compile(packs: toCompile, using: engine)
        } catch {
            throw ScanClassifyError.packsUnavailable
        }
        guard corePacksAreReady(snapshots: loaded, compiled: compiled) else {
            throw ScanClassifyError.packsUnavailable
        }

        self.enabledPacks = enabledPacks
        self.snapshots = loaded
        self.compiled = compiled
        self.engine = engine
    }

    /// One finding per deny outcome. Allows and indeterminates are dropped.
    public func classify(_ events: [ExtractedEvent]) -> [ScanFinding] {
        Self.findings(in: events, verdict: verdict(on:))
    }

    /// All a verdict here depends on: there is no live I/O, clock or policy.
    struct Question: Hashable {
        var command: ShellCommand
        var workingDirectory: WorkingDirectory?

        /// By bytes: `String` takes `é` and `e` + accent for one text, and
        /// `;` and its Greek look-alike, but a shell and the packs do not.
        static func == (one: Self, other: Self) -> Bool {
            func same(_ one: String?, _ other: String?) -> Bool { one.map { Array($0.utf8) } == other.map { Array($0.utf8) } }
            return same(one.command.rawValue, other.command.rawValue)
                && same(one.workingDirectory?.rawValue, other.workingDirectory?.rawValue)
        }
    }

    struct DenyVerdict {
        var ruleID: RuleID
        var matchingView: MatchingView
    }

    /// Asks `verdict` once per distinct question. Agents repeat themselves.
    static func findings(
        in events: [ExtractedEvent],
        verdict: (Question) -> DenyVerdict?
    ) -> [ScanFinding] {
        var findings: [ScanFinding] = []
        var answers: [Question: DenyVerdict?] = [:]
        for event in events {
            let question = Question(command: event.command, workingDirectory: event.workingDirectory)
            let answer: DenyVerdict?
            if let known = answers[question] {
                answer = known
            } else {
                answer = verdict(question)
                answers.updateValue(answer, forKey: question)
            }
            guard let deny = answer else { continue }
            findings.append(
                ScanFinding(
                    host: event.host,
                    sessionID: event.sessionID,
                    sourcePath: event.sourcePath,
                    occurredAt: event.occurredAt,
                    ruleID: deny.ruleID,
                    matchingView: deny.matchingView,
                    count: 1,
                    lastSeen: event.occurredAt
                )
            )
        }
        return findings
    }

    /// Nil for an allow or an indeterminate.
    func verdict(on question: Question) -> DenyVerdict? {
        // Unwrap starts from store cwd so relative `-C` / `--chdir` cannot
        // drop `..` against a nil base and then classify against the store path.
        let result = evaluateWithSemantics(
            EvaluationRequest(command: question.command, enabledPacks: enabledPacks),
            packs: snapshots,
            engine: engine,
            compiled: compiled,
            workingDirectory: question.workingDirectory,
            gitProbe: { _ in .unprobed },
            filesystemProbe: { _ in Self.lexicalFilesystemContext(in: question.workingDirectory) }
        )
        guard case .deny(let deny, _) = result.outcome else { return nil }
        return DenyVerdict(ruleID: deny.ruleID, matchingView: result.matchingView)
    }

    /// Probed lexical world when the store already recorded cwd. No live I/O.
    private static func lexicalFilesystemContext(
        in workingDirectory: WorkingDirectory?
    ) -> FilesystemAnalysisWorld {
        guard let cwd = workingDirectory else {
            return .unprobed
        }
        return .probed(
            FilesystemAnalysisContext(
                workingDirectory: cwd,
                catalog: .dayOne,
                facts: []
            )
        )
    }
}
