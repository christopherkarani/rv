import RVDomain

extension HookHost {
    /// The agent's own name in a sentence: `Claude Code lost rv's hook`.
    public var agentName: String {
        switch self {
        case .claude: "Claude Code"
        default: displayName
        }
    }
}

/// Doctor's words for proof calls (`HookProof`) and lost hooks.
public enum DoctorProofWords {
    /// `Codex's hook didn't stop rm -rf ~`.
    public static func didntStop(_ host: HookHost) -> String {
        "\(host.agentName)'s hook didn't stop \(HookProof.command)"
    }

    /// `Claude Code lost rv's hook`.
    public static func lost(_ host: HookHost) -> String {
        "\(host.agentName) lost rv's hook"
    }

    /// Why a proof failed, grey after the finding: `it timed out after 3s`.
    public static func detail(_ outcome: HookProofOutcome) -> String {
        switch outcome {
        case .proved: "proved"
        case .timedOut: "it timed out after \(HookProof.overallTimeoutMilliseconds / 1000)s"
        case .answeredAllow: "it answered allow"
        case .answeredAsk: "it asked instead of stopping"
        case .couldNotRun: "it couldn't run"
        }
    }

    /// The grey line under a lost hook.
    public static let lostDetail = "rv set it up before, and the hook is gone"

    /// `10 agents' hooks didn't stop rm -rf ~`, one finding for many.
    public static func didntStop(count: Int) -> String {
        "\(count) agents' hooks didn't stop \(HookProof.command)"
    }

    /// `3 agents lost rv's hook`.
    public static func lost(count: Int) -> String {
        "\(count) agents lost rv's hook"
    }

    /// The verdict's suffix after a run where every agent proved.
    public static let provedJustNow = "· proved just now"
}

extension DoctorViewModel {
    /// Proof calls that did not end in a stop, in display order.
    public var unprovedHosts: [HookProofResult] {
        (proofs ?? []).filter { $0.isProved == false && isWatched($0) == false }
    }

    /// Under `rv observe on`, the proofs that answered allow: the hook ran
    /// and rvd let it through, as observe does.
    public var watchedHosts: [HookProofResult] {
        (proofs ?? []).filter(isWatched)
    }

    private func isWatched(_ proof: HookProofResult) -> Bool {
        observingAll && proof.outcome == .answeredAllow
    }

    /// Whether proofs ran and every wired agent proved.
    public var allProved: Bool {
        guard let proofs, proofs.isEmpty == false else { return false }
        return proofs.allSatisfy(\.isProved)
    }
}
