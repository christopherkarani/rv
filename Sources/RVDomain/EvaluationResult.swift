public struct MatchSpan: Sendable, Equatable, Codable {
    public var start: Int
    public var end: Int

    public init(start: Int, end: Int) {
        self.start = start
        self.end = end
    }
}

public struct RuleMatch: Sendable, Equatable, Codable {
    public var ruleID: RuleID
    public var packID: PackID { ruleID.pack }
    public var patternName: String { ruleID.pattern }
    public var severity: Severity
    public var reason: String
    public var explanation: String?
    public var regex: String?
    public var span: MatchSpan?
    public var matchedText: String?
    public var searchText: String?

    public init(
        ruleID: RuleID,
        severity: Severity,
        reason: String,
        explanation: String? = nil,
        regex: String? = nil,
        span: MatchSpan? = nil,
        matchedText: String? = nil,
        searchText: String? = nil
    ) {
        self.ruleID = ruleID
        self.severity = severity
        self.reason = reason
        self.explanation = explanation
        self.regex = regex
        self.span = span
        self.matchedText = matchedText
        self.searchText = searchText
    }

    enum CodingKeys: String, CodingKey {
        case ruleID
        case packID
        case patternName
        case severity
        case reason
        case explanation
        case regex
        case span
        case matchedText
        case searchText
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        ruleID = try container.decode(RuleID.self, forKey: .ruleID)
        if let packID = try container.decodeIfPresent(PackID.self, forKey: .packID),
           packID != ruleID.pack
        {
            throw DecodingError.dataCorruptedError(
                forKey: .packID,
                in: container,
                debugDescription: "RuleMatch packID must equal ruleID.pack"
            )
        }
        if let patternName = try container.decodeIfPresent(String.self, forKey: .patternName),
           patternName != ruleID.pattern
        {
            throw DecodingError.dataCorruptedError(
                forKey: .patternName,
                in: container,
                debugDescription: "RuleMatch patternName must equal ruleID.pattern"
            )
        }
        severity = try container.decode(Severity.self, forKey: .severity)
        reason = try container.decode(String.self, forKey: .reason)
        explanation = try container.decodeIfPresent(String.self, forKey: .explanation)
        regex = try container.decodeIfPresent(String.self, forKey: .regex)
        span = try container.decodeIfPresent(MatchSpan.self, forKey: .span)
        matchedText = try container.decodeIfPresent(String.self, forKey: .matchedText)
        searchText = try container.decodeIfPresent(String.self, forKey: .searchText)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(ruleID, forKey: .ruleID)
        try container.encode(packID, forKey: .packID)
        try container.encode(patternName, forKey: .patternName)
        try container.encode(severity, forKey: .severity)
        try container.encode(reason, forKey: .reason)
        try container.encodeIfPresent(explanation, forKey: .explanation)
        try container.encodeIfPresent(regex, forKey: .regex)
        try container.encodeIfPresent(span, forKey: .span)
        try container.encodeIfPresent(matchedText, forKey: .matchedText)
        try container.encodeIfPresent(searchText, forKey: .searchText)
    }
}

public struct SafeMatch: Sendable, Equatable, Codable {
    public var packID: PackID
    public var patternName: String

    public init(packID: PackID, patternName: String) {
        self.packID = packID
        self.patternName = patternName
    }

    /// pack:pattern, same construction as `RuleMatch.ruleID`.
    public var ruleID: RuleID {
        RuleID(pack: packID, pattern: patternName)
    }
}

/// How an evaluation reached its verdict. Closed over exactly the field
/// combinations `evaluate` produces; parallel-field states are unrepresentable.
public enum EvaluationOutcome: Sendable, Equatable {
    /// allow, quick-reject fired before any walker ran.
    case quickRejected
    /// allow, no hits.
    case plain
    /// allow, safe rule hit only.
    case safeOnly(SafeMatch)
    /// allow, destructive rule hit below block severity, plus optional safe hit.
    case hit(RuleMatch, safe: SafeMatch?)
    /// deny, with the matching rule when the walker recorded it.
    case deny(Deny, matched: RuleMatch?)
    case indeterminate(IndeterminateReason)
}

extension EvaluationOutcome {
    /// The public verdict this outcome projects onto.
    public var decision: Decision {
        switch self {
        case .quickRejected, .plain, .safeOnly, .hit:
            return .allow
        case .deny(let deny, _):
            return .deny(deny)
        case .indeterminate(let reason):
            return .indeterminate(reason)
        }
    }

    /// Explain/classify rule identity. Deny uses `Deny.ruleID`, never `matched?.ruleID`.
    public var explainRuleID: RuleID? {
        switch self {
        case .hit(let match, _):
            return match.ruleID
        case .deny(let deny, _):
            return deny.ruleID
        case .quickRejected, .plain, .safeOnly, .indeterminate:
            return nil
        }
    }

    /// Explain/classify pack identity. Deny uses `Deny.ruleID.pack`.
    public var explainPackID: PackID? {
        switch self {
        case .hit(let match, _):
            return match.packID
        case .safeOnly(let safe):
            return safe.packID
        case .deny(let deny, _):
            return deny.ruleID.pack
        case .quickRejected, .plain, .indeterminate:
            return nil
        }
    }

    var matched: RuleMatch? {
        switch self {
        case .hit(let match, _):
            return match
        case .deny(_, let match):
            return match
        case .quickRejected, .plain, .safeOnly, .indeterminate:
            return nil
        }
    }

    var matchedSafe: SafeMatch? {
        switch self {
        case .hit(_, let safe):
            return safe
        case .safeOnly(let safe):
            return safe
        case .quickRejected, .plain, .deny, .indeterminate:
            return nil
        }
    }

    var quickRejected: Bool {
        if case .quickRejected = self { return true }
        return false
    }

    static func composing(
        decision: Decision,
        matched: RuleMatch?,
        matchedSafe: SafeMatch?,
        quickRejected: Bool
    ) throws(EvaluationResultDecodingError) -> EvaluationOutcome {
        switch decision {
        case .allow:
            if quickRejected {
                if matched == nil, matchedSafe == nil {
                    return .quickRejected
                }
            } else if let matched {
                return .hit(matched, safe: matchedSafe)
            } else if let matchedSafe {
                return .safeOnly(matchedSafe)
            } else {
                return .plain
            }
        case .deny(let deny):
            if !quickRejected, matchedSafe == nil {
                return .deny(deny, matched: matched)
            }
        case .indeterminate(let reason):
            if matched == nil, matchedSafe == nil, !quickRejected {
                return .indeterminate(reason)
            }
        }
        throw EvaluationResultDecodingError(
            decision: decision,
            matchedPresent: matched != nil,
            matchedSafePresent: matchedSafe != nil,
            quickRejected: quickRejected
        )
    }
}

/// Wire-level rejection of EvaluationResult field combinations no producer emits.
package struct EvaluationResultDecodingError: Error, Equatable, Sendable, CustomStringConvertible {
    package let decision: Decision
    package let matchedPresent: Bool
    package let matchedSafePresent: Bool
    package let quickRejected: Bool

    package var description: String {
        "impossible EvaluationResult combination: decision=\(decision) "
            + "matched=\(matchedPresent) matchedSafe=\(matchedSafePresent) "
            + "quickRejected=\(quickRejected)"
    }

    init(
        decision: Decision,
        matchedPresent: Bool,
        matchedSafePresent: Bool,
        quickRejected: Bool
    ) {
        self.decision = decision
        self.matchedPresent = matchedPresent
        self.matchedSafePresent = matchedSafePresent
        self.quickRejected = quickRejected
    }
}

public struct EvaluationResult: Sendable, Equatable {
    public var outcome: EvaluationOutcome
    /// T1-normalized command text this result was decided on.
    public var matchingView: MatchingView
    /// Typed analyzer hit. `.unknown` is omitted from the evaluate wire.
    public var analysis: SemanticAnalysis
    /// In-process hard-policy bind for the hook door. Not on the Codable wire.
    public var boundReview: BoundReview?
    /// What set off a stop rv raises on its own (self-protection, the
    /// observe floor): a path it protects, or what is in the command.
    /// Presentation only: never part of the verdict, so `==` ignores it.
    public var cause: StopCause?
    /// The command this verdict was decided on when it is not the written
    /// one: a resolved spelling (`pu\sh` read as `push`), what `rv run`
    /// starts, or the body of a `$( )` that bash runs first
    /// (`judgingHiddenCommands`). A reader that
    /// re-reads the command text for this verdict (the lean cut rules)
    /// reads this. In-process only, like `boundReview`; `matchingView`
    /// stays the written command's, the grant key.
    public var judgedText: ShellCommand?
    /// For an allow of a line that does not write a program's name out
    /// (`$(which perl) -e …`): the texts a later check reads for it
    /// (`readings(of:)`). The first stands for the written line, with the
    /// names it gives in place; the rest are what else the shell may run.
    /// On a stop, the readings rv could not read or no judge scored. Empty
    /// when the written text says it all. In-process only.
    public var headReadings: [ShellCommand] = []

    /// The texts a check of this allow reads for the `written` command.
    public func readings(of written: ShellCommand) -> [ShellCommand] {
        headReadings.isEmpty ? [written] : headReadings
    }

    public var decision: Decision { outcome.decision }

    public init(
        outcome: EvaluationOutcome,
        matchingView: MatchingView = MatchingView(""),
        analysis: SemanticAnalysis = .unknown
    ) {
        self.init(
            outcome: outcome,
            matchingView: matchingView,
            analysis: analysis,
            boundReview: nil
        )
    }

    public init(
        outcome: EvaluationOutcome,
        matchingView: MatchingView,
        analysis: SemanticAnalysis,
        boundReview: BoundReview?
    ) {
        self.outcome = outcome
        self.matchingView = matchingView
        self.analysis = analysis
        self.boundReview = boundReview
    }

    /// Codable / IPC projection. Never carries `boundReview`.
    public var wire: EvaluationResult {
        var wire = EvaluationResult(outcome: outcome, matchingView: matchingView, analysis: analysis)
        wire.cause = cause
        return wire
    }

    /// This result with `cause` set.
    public func causedBy(_ cause: StopCause?) -> EvaluationResult {
        var copy = self
        copy.cause = cause
        return copy
    }

    /// The verdict alone: `cause` is presentation, `judgedText` and
    /// `headReadings` name where it was read; none is compared.
    public static func == (lhs: EvaluationResult, rhs: EvaluationResult) -> Bool {
        lhs.outcome == rhs.outcome && lhs.matchingView == rhs.matchingView && lhs.analysis == rhs.analysis
            && lhs.boundReview == rhs.boundReview
    }

    /// Hook-door evaluation. `bound` is always present: the in-process
    /// field, or the pack projection when the field is nil. `live.result`
    /// is this session — pack projection does not write the field.
    public var live: LiveEvaluation {
        LiveEvaluation(self)
    }

    /// Host-door pending identity. Fingerprint is `ActionFingerprint.make`, never
    /// analyzer `shell:git.*` / `shell:fs.*`. Effects come from analyzed git or
    /// filesystem actions; unknown and unwrap-limited may be empty.
    public func pendingAction(
        host: HookHost,
        session: SessionID?,
        cwd: WorkingDirectory?,
        command: ShellCommand
    ) -> ProposedAction {
        return .shell(
            ProposedAction.hostDoorShell(
                host: host,
                session: session,
                cwd: cwd,
                command: command,
                analysis: analysis
            )
        )
    }
}

/// Hook-door evaluation. `bound` is always present.
///
/// The Evaluate session field stays optional so a pack deny can still reach
/// the Policy gate and mint. Ask and encode read `bound`: the session field
/// if present, otherwise `BoundReview.packProjected`. `result` is that
/// session, not a reconstructed bind — pack projection must not skip
/// allow-once. IPC `wire` still strips the field; `bound` rebuilds pack
/// projection from the decoded decision.
public struct LiveEvaluation: Sendable, Equatable {
    /// Evaluate session this hook-door view was projected from.
    public var result: EvaluationResult

    public var outcome: EvaluationOutcome { result.outcome }
    public var matchingView: MatchingView { result.matchingView }
    public var analysis: SemanticAnalysis { result.analysis }
    public var bound: BoundReview { BoundReview.packProjected(from: result) }
    public var decision: Decision { result.decision }

    /// Codable / IPC projection. Never carries `bound`.
    public var wire: EvaluationResult { result.wire }

    public init(
        outcome: EvaluationOutcome,
        matchingView: MatchingView,
        analysis: SemanticAnalysis,
        bound: BoundReview
    ) {
        self.result = EvaluationResult(
            outcome: outcome,
            matchingView: matchingView,
            analysis: analysis,
            boundReview: bound
        )
    }

    /// Creates the hook-door evaluation from an Evaluate session result.
    public init(_ result: EvaluationResult) {
        self.result = result
    }
}

extension EvaluationResult: Codable {
    enum CodingKeys: String, CodingKey {
        case decision
        case matched
        case matchedSafe
        case quickRejected
        case matchingView
        case analysis
        case cause
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decision = try container.decode(Decision.self, forKey: .decision)
        let matched = try container.decodeIfPresent(RuleMatch.self, forKey: .matched)
        let matchedSafe = try container.decodeIfPresent(SafeMatch.self, forKey: .matchedSafe)
        let quickRejected = try container.decodeIfPresent(Bool.self, forKey: .quickRejected) ?? false
        outcome = try .composing(
            decision: decision,
            matched: matched,
            matchedSafe: matchedSafe,
            quickRejected: quickRejected
        )
        matchingView = try container.decodeIfPresent(MatchingView.self, forKey: .matchingView)
            ?? MatchingView("")
        analysis = try container.decodeIfPresent(SemanticAnalysis.self, forKey: .analysis) ?? .unknown
        boundReview = nil
        // An unreadable cause is dropped, never a failed decode: it only
        // explains a verdict.
        cause = try? container.decodeIfPresent(StopCause.self, forKey: .cause)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(outcome.decision, forKey: .decision)
        if let matched = outcome.matched {
            try container.encode(matched, forKey: .matched)
        }
        if let matchedSafe = outcome.matchedSafe {
            try container.encode(matchedSafe, forKey: .matchedSafe)
        }
        try container.encode(outcome.quickRejected, forKey: .quickRejected)
        try container.encode(matchingView, forKey: .matchingView)
        if analysis != .unknown {
            try container.encode(analysis, forKey: .analysis)
        }
        try container.encodeIfPresent(cause, forKey: .cause)
    }
}
