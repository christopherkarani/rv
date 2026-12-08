import Dispatch
import Foundation
import RVDomain
import RVIPC
import Synchronization

/// Plan piece 4.5 at the proxy: what a project's boxes send to hosts rv
/// hasn't seen, counted as the egress proxy relays it toward the host (TLS
/// records included, nothing decrypted). One per project: the workspace
/// supervisor owns it and every runtime's proxy feeds it, so agents in one
/// project share one count and one answer per host.
///
/// Small uploads pass and are logged (the first time a host is counted).
/// The write that takes a host past ``UnknownHostUploadMeter/threshold``
/// is held and asked about once, through the same approval surface as a
/// gateway ask (the runtime's admission channel, so it needs the runtime's
/// agent identity). Yes holds for that host for the project's life; no
/// refuses it from then on. A request held past the wait is closed and the
/// ask stays open: the next write to that host picks up the answer.
final class ProjectUploadMeter: Sendable {
    /// What rv logs about one host.
    enum Line: Sendable, Equatable {
        /// First bytes to a host rv hasn't seen: passed and counted.
        case counting(host: String, total: Int)
        /// Past the threshold: the user is asked.
        case asked(host: String, total: Int)
        case allowed(host: String)
        case refused(host: String)
        /// No approval surface to ask (no agent identity, service down):
        /// the write is refused and the next one asks again.
        case unavailable(host: String)

        var text: String {
            switch self {
            case .counting(let host, let total):
                "rv: upload to \(host) (a host rv hasn't seen): \(total) bytes so far, passed"
            case .asked(let host, let total):
                "rv: upload to \(host) passed \(UnknownHostUploadMeter.threshold / 1024) KB (\(total / 1024) KB); asking"
            case .allowed(let host): "rv: uploads to \(host) allowed for this project"
            case .refused(let host): "rv: uploads to \(host) refused for this project"
            case .unavailable(let host): "rv: upload to \(host) held: no one to ask, refused"
            }
        }
    }

    private struct Parked: Sendable {
        var approval: CreatedActionApproval
        var approver: SecretRequestApprover
        var digest: String
    }

    private struct State: Sendable {
        var meter: UnknownHostUploadMeter
        var parked: [String: Parked] = [:]
        /// Hosts whose approval is being filed right now.
        var filing: Set<String> = []
        var logged: Set<String> = []
    }

    private let state: Mutex<State>
    let timing: GatewayApprovalTiming
    private let log: @Sendable (Line) -> Void

    init(
        threshold: Int = UnknownHostUploadMeter.threshold,
        timing: GatewayApprovalTiming = .standard,
        log: @escaping @Sendable (Line) -> Void = { StderrWriter.write(Data(($0.text + "\n").utf8)) }
    ) {
        self.state = Mutex(State(meter: UnknownHostUploadMeter(threshold: threshold)))
        self.timing = timing
        self.log = log
    }

    /// The bytes counted toward `host` so far.
    func sent(to host: String) -> Int {
        state.withLock { $0.meter.sent[host.lowercased()] ?? 0 }
    }

    /// Called before the proxy writes `bytes` toward `host`. True forwards
    /// them; false closes the connection. `approver` is the asking
    /// runtime's admission channel (nil before its spawn finished).
    func admit(host: String, bytes: Int, approver: SecretRequestApprover?) -> Bool {
        let host = host.lowercased()
        enum Step {
            case pass(log: Line?)
            case refuse
            case ask(total: Int)
            case wait(Parked)
            case busy
        }
        let step = state.withLock { state -> Step in
            switch state.meter.record(host: host, bytes: bytes) {
            case .known, .allowed:
                return .pass(log: nil)
            case .counting(let total):
                return .pass(log: state.logged.insert(host).inserted ? .counting(host: host, total: total) : nil)
            case .refused:
                return .refuse
            case .askNow(let total):
                state.filing.insert(host)
                return .ask(total: total)
            case .awaitingAnswer:
                if let parked = state.parked[host] { return .wait(parked) }
                // Another relay is filing this very ask: hold nothing, refuse this write.
                guard state.filing.contains(host) == false else { return .busy }
                state.filing.insert(host)
                return .ask(total: state.meter.sent[host] ?? 0)
            }
        }
        switch step {
        case .pass(let line):
            if let line { log(line) }
            return true
        case .refuse, .busy:
            return false
        case .ask(let total):
            log(.asked(host: host, total: total))
            return ask(host: host, total: total, approver: approver)
        case .wait(let parked):
            return resolve(parked, host: host)
        }
    }

    private func ask(host: String, total: Int, approver: SecretRequestApprover?) -> Bool {
        let proposed = ProposedAction.secretRequest(Self.action(host: host, total: total))
        guard let approver, let subject = approver.subject(), subject.agent?.isUsable == true,
            let created = approver.asker.createApproval(
                subject: subject, action: proposed, reason: .mandatoryHuman,
                policyContext: "edge: upload to \(host), a host rv hasn't seen")
        else {
            state.withLock { _ = $0.filing.remove(host) }
            log(.unavailable(host: host))
            return false
        }
        let parked = Parked(approval: created, approver: approver, digest: CanonicalActionDigest.sha256Hex(of: proposed))
        state.withLock {
            $0.parked[host] = parked
            $0.filing.remove(host)
        }
        return resolve(parked, host: host)
    }

    /// Waits up to the timing's wait for the answer to `parked`.
    private func resolve(_ parked: Parked, host: String) -> Bool {
        let asker = parked.approver.asker
        let deadline = DispatchTime.now() + timing.wait
        while true {
            switch asker.approvalStatus(parked.approval) {
            case .authorized:
                // Single use: whoever consumes it records the answer for every relay.
                let consumed = asker.consumeApproval(parked.approval, actionDigestHex: parked.digest)
                return settle(host, parked: parked, answer: consumed ? .allowed : nil)
            case .denied:
                return settle(host, parked: parked, answer: .refused)
            case .pending, .awaitingAuthentication, nil:
                guard DispatchTime.now() < deadline else { return false }
                Thread.sleep(forTimeInterval: timing.poll)
            case .consumed, .cancelled, .expired, .invalidated, .failed, .unknown:
                // Nobody said no: withdraw, and the next write asks again.
                return settle(host, parked: parked, answer: nil)
            }
        }
    }

    /// Records `answer` (nil withdraws the ask) and says whether to forward.
    private func settle(_ host: String, parked: Parked, answer: UnknownHostUploadMeter.Answer?) -> Bool {
        let outcome = state.withLock { state -> UnknownHostUploadMeter.Event in
            // A concurrent relay may have settled this host already.
            if state.parked[host]?.approval.approvalID == parked.approval.approvalID {
                state.parked[host] = nil
                if let answer { state.meter.answer(answer, for: host) }
            }
            return state.meter.record(host: host, bytes: 0)
        }
        switch outcome {
        case .allowed:
            if answer == .allowed { log(.allowed(host: host)) }
            return true
        case .refused:
            if answer == .refused { log(.refused(host: host)) }
            return false
        case .known, .counting, .askNow, .awaitingAnswer:
            return false
        }
    }

    /// The ask, in the shape the approval surface already shows: bound to
    /// the host alone (a yes is for the host, not one request), with the
    /// question as its one operation header.
    static func action(host: String, total: Int) -> SecretRequestAction {
        let bound = RVDigest.sha256Hex(Array("rv.edge.upload.v1\n\(host)".utf8))
        return SecretRequestAction(
            secret: "no rv key: upload to a new host", method: "UPLOAD", host: host, path: "",
            targetSHA256: bound, bodySHA256: bound, bodyBytes: total, headersSHA256: bound,
            operationHeaders: [
                SecretRequestAction.Header(name: "x-rv-edge", value: UnknownHostUploadMeter.question(host: host, total: total))
            ])
    }
}
