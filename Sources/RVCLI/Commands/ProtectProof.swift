import Foundation
import RVDomain
import RVIPC
import RVPolicy
import RVService
import Synchronization

/// rvd's answer to one test command (`explain`: a peek that logs no
/// decision, spends no grant and runs nothing).
enum ProtectProbeAnswer: Equatable, Sendable {
    /// rvd would stop it; `rule` is the rule that did.
    case stopped(rule: RuleID)
    case runs
    /// No answer in time, or neither (indeterminate). Proof of nothing.
    case noAnswer
}

/// The proof `rv protect` shows before it says done (choice 4 of the
/// approved mockup): rvd is using the new set, and a test command from
/// the tool's own examples is stopped. Fail closed: only a stop by the
/// pack itself is proof; anything else never reads as ✓.
enum ProtectProof {
    /// How long "Waiting for rvd" waits for rvd to load the new set.
    static let waitLimit: TimeInterval = 2
    static let pollInterval: TimeInterval = 0.15
    static let callTimeout: TimeInterval = 2

    enum Waited: Equatable {
        case using
        /// rvd answered, but not with a stop from the pack.
        case notUsing
        case noAnswer
    }

    /// Asks until the pack (nil: any rule, for a sentence rule) stops
    /// `command`, or `waitLimit` passes.
    static func waitForRvd(_ command: String, pack: PackID?, home: HomeDirectory?) -> Waited {
        let deadline = Date().addingTimeInterval(waitLimit)
        var answered = false
        while true {
            switch probe(command, home: home) {
            case .stopped(let rule) where pack == nil || rule.pack == pack:
                return .using
            case .stopped, .runs:
                answered = true
            case .noAnswer:
                break
            }
            guard Date() < deadline else { return answered ? .notUsing : .noAnswer }
            Thread.sleep(forTimeInterval: pollInterval)
        }
    }

    /// One `explain` round trip: the seam in tests, the hook-consult door
    /// to the installed rvd otherwise.
    static func probe(_ command: String, home: HomeDirectory?) -> ProtectProbeAnswer {
        if let context = CLIProcess.context {
            return context.protectProbe?(command) ?? .noAnswer
        }
        guard let home else { return .noAnswer }
        let client = ServiceClient.probing(home: home)
        let answer = Mutex(ProtectProbeAnswer.noAnswer)
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            let result = await ask(client, command: command, home: home)
            answer.withLock { $0 = result }
            done.signal()
        }
        guard done.wait(timeout: .now() + callTimeout) == .success else { return .noAnswer }
        return answer.withLock { $0 }
    }

    private static func ask(_ client: ServiceClient, command: String, home: HomeDirectory) async -> ProtectProbeAnswer {
        guard let transport = client.transport else { return .noAnswer }
        do {
#if !canImport(XPC)
            let ack = try await transport.helloHookConsult(clientSemver: ProtocolVersion.serviceSemver)
            guard ack.protocolName == ProtocolVersion.name else { return .noAnswer }
#endif
            let reply = try await client.send(
                ExplainCall(params: ExplainParams(
                    request: GatedEvaluate.makeRequest(command: ShellCommand(rawValue: command), home: home))),
                using: transport,
                timeoutMs: Int(callTimeout * 1000),
                hookConsult: true)
            switch reply.result.decision {
            case .deny(let deny): return .stopped(rule: deny.ruleID)
            case .allow: return .runs
            case .indeterminate: return .noAnswer
            }
        } catch {
            return .noAnswer
        }
    }
}
