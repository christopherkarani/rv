import RVDomain
import RVHooks

/// The files one decoded call names, in order, as `host cwd session Tool path`.
/// Empty when the call is no file tool.
func filesDecoded(_ outcome: HookDecodeOutcome) -> [String] {
    let requests: [HookRequest] = switch outcome {
    case .request(let request): [request]
    case .requests(let first, let rest): [first] + rest
    case .foreign, .sessionStart, .malformed: []
    }
    return requests.compactMap { request in
        guard case .file(let host, let file, let cwd, _) = request else { return nil }
        let session = request.session?.rawValue ?? "-"
        return "\(host.rawValue) \(cwd?.rawValue ?? "-") \(session) \(file.kind.ledgerName) \(file.path.rawValue)"
    }
}

/// Test-local HookEvaluateWorld. Omitted file port returns indeterminate
/// so the file deny presentation emits the core-packs indeterminate stop.
func hookWorld(
    evaluate: @escaping @Sendable (ShellCommand, WorkingDirectory?) async -> EvaluationResult,
    evaluateFile: (@Sendable (FileToolAction, WorkingDirectory?) async -> EvaluationResult)? = nil,
    mintOnDeny: (@Sendable (EvaluationResult, WorkingDirectory?) async -> AllowOnceUnlockMint?)? =
        nil,
    recordHostAsk: (@Sendable (HookRequest, ProposedAction) async throws -> Void)? = nil
) -> HookEvaluateWorld {
    let incomplete = EvaluationResult(outcome: .indeterminate(.corePacksUnavailable))
    return HookEvaluateWorld(
        evaluate: evaluate,
        evaluateFile: evaluateFile ?? { _, _ in incomplete },
        mintOnDeny: mintOnDeny ?? { _, _ in nil },
        recordHostAsk: recordHostAsk ?? { _, _ in }
    )
}
