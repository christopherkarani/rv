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

    /// Commands tried per pack before giving up on seeing its own rule.
    static let triesPerPack = 12

    /// One pack and the commands that can show it at work, best first.
    struct PackTest: Equatable {
        let pack: PackID
        let commands: [String]
    }

    enum Waited: Equatable {
        case using
        /// rvd answered, but not with a stop from the pack.
        case notUsing
        case noAnswer
    }

    /// How testing a tool ended. Only `stopped` is proof.
    enum Outcome: Equatable {
        /// Every pack stopped a command with its own rule; the first one.
        case stopped(String)
        /// rvd let this one run.
        case ran(String)
        /// Every command was stopped, but always by another pack first.
        case hidden(String)
        case noAnswer
    }

    /// Asks until any rule stops `command` (a sentence rule's proof), or
    /// `waitLimit` passes.
    static func waitForRvd(_ command: String, home: HomeDirectory?) -> Waited {
        var answered = false
        let stopped = poll {
            switch probe(command, home: home) {
            case .stopped: return true
            case .runs: answered = true
            case .noAnswer: break
            }
            return false
        }
        return stopped ? .using : answered ? .notUsing : .noAnswer
    }

    /// Asks until every pack stops a command with its own rule, or
    /// `waitLimit` passes: rvd may still be loading the new set, so the
    /// last answer counts, not the first.
    static func waitForRvd(_ tests: [PackTest], home: HomeDirectory?) -> Outcome {
        var last = Outcome.noAnswer
        _ = poll {
            last = probe(tests, home: home)
            if case .stopped = last { return true }
            return false
        }
        return last
    }

    /// Each pack's commands in turn until its own rule stops one.
    static func probe(_ tests: [PackTest], home: HomeDirectory?) -> Outcome {
        var first: String?
        // A tool's packs overlap (GitHub's secrets and its Actions secrets):
        // one of them stopping the other's test is the tool at work.
        let tool = Set(tests.map(\.pack))
        for test in tests {
            var own: String?
            var shared: String?
            for command in test.commands where own == nil {
                switch probe(command, home: home) {
                case .stopped(let rule):
                    if rule.pack == test.pack { own = command } else if shared == nil, tool.contains(rule.pack) { shared = command }
                case .runs: return .ran(command)
                case .noAnswer: return .noAnswer
                }
            }
            guard let own = own ?? shared else { return .hidden(test.commands.first ?? "") }
            if first == nil { first = own }
        }
        return first.map(Outcome.stopped) ?? .noAnswer
    }

    /// Whether the rvd that would answer reads `home`. XPC finds the login
    /// user's rvd whatever `HOME` says, so under another `HOME` its answer
    /// is about other settings: a tool just turned on here would read as
    /// "rvd let a test through". A socket is found through `home` itself.
    static func reachesRvd(of home: HomeDirectory) -> Bool {
#if canImport(XPC)
        guard let login = BoxRun.passwdHome() else { return true }
        func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
        return real(login.rawValue) == real(home.rawValue)
#else
        return true
#endif
    }

    /// No rvd to ask because `HOME` isn't the login home: nothing is wrong
    /// with rvd, so `rv doctor` is no help.
    static func isElsewhere(_ home: HomeDirectory) -> Bool {
        CLIProcess.context == nil && reachesRvd(of: home) == false
    }

    /// What helps when `isElsewhere`.
    static let elsewhereNext = "Run it from your own home to test a stop."

    /// Why nothing was proven, after "◐".
    static func unanswered(_ home: HomeDirectory) -> String {
        isElsewhere(home) == false ? "rvd isn't answering, so nothing is checked yet"
            : "rvd uses your own home, so nothing is tested here"
    }

    private static func poll(_ proven: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(waitLimit)
        while true {
            if proven() { return true }
            guard Date() < deadline else { return false }
            Thread.sleep(forTimeInterval: pollInterval)
        }
    }

    /// One `explain` round trip: the seam in tests, the hook-consult door
    /// to the installed rvd otherwise.
    static func probe(_ command: String, home: HomeDirectory?) -> ProtectProbeAnswer {
        if let context = CLIProcess.context {
            return context.protectProbe?(command) ?? .noAnswer
        }
        guard let home, reachesRvd(of: home) else { return .noAnswer }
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
