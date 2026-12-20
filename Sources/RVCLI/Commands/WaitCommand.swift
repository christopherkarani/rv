#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import ArgumentParser
import Foundation
import RVDomain
import RVIPC
import RVPolicy
import RVTheme

/// `rv wait <code>`: retired with the plain stop (18 Dec). rv stops print
/// no codes and nothing waits on a person's answer, so it prints one line
/// and exits 1. Hidden from help. `WaitRun` and its read-only ports stay
/// for the Teams approvals that come later.
struct Wait: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "wait",
        abstract: "rv doesn't use codes. Run the command yourself, in your terminal.",
        shouldDisplay: false
    )

    @Argument(help: "A code from an older rv's stop.")
    var code: String?

    @Option(name: .long, help: .hidden)
    var timeout: Int?

    func run() async throws {
        try CommandContext.fail(NoCodes.line + "\n", exitCode: 1)
    }
}

// MARK: - Ports (read-only by construction)

/// The unlock ledger's rows now. Read-only: the port has no write.
protocol WaitLedger: Sendable {
    func rows(now: Date) async -> [WaitLedgerRow]
}

/// One I1 `events` long poll. Read-only: the port has no other call.
protocol WaitEvents: Sendable {
    func poll(_ params: EventsParams) async -> WaitPoll
}

/// What one poll told `rv wait`.
enum WaitPoll: Equatable, Sendable {
    case events(EventsReply)
    /// rvd predates `events`, or is not running: wait on the ledger alone.
    case unavailable
}

struct LiveWaitLedger: WaitLedger {
    let store: AllowOnceStore

    func rows(now: Date) async -> [WaitLedgerRow] {
        await store.list(now: now).map(WaitLedgerRow.init)
    }
}

/// Events over the I1 `events` call (swap in the I2 helper here once it
/// lands). The client is private and `poll` makes only that call, plus
/// the hello its channel needs.
struct LiveWaitEvents: WaitEvents {
    private let client: ServiceClient

    init(client: ServiceClient = ServiceClient()) {
        self.client = client
    }

    func poll(_ params: EventsParams) async -> WaitPoll {
        switch await client.liveEvents(params) {
        case .success(.events(let reply)): return .events(reply)
        case .success(.unsupported), .failure: return .unavailable
        }
    }
}

// MARK: - The loop (shell)

/// Waits for one code's answer: re-reads the ledger after every poll, and
/// ends at an answer, at rvd restarting, or at `limit`.
struct WaitRun: Sendable {
    /// Under the 2 minute default of an agent's shell tool, so the agent
    /// sees "still waiting" instead of a killed command.
    static let defaultLimit: Duration = .seconds(100)
    /// The longest one poll waits: how stale the ledger read can be.
    static let pollWaitMs = 1_000

    let ledger: any WaitLedger
    let events: any WaitEvents
    let limit: Duration
    var clock: @Sendable () -> Date = { Date() }
    var monotonic: @Sendable () -> ContinuousClock.Instant = { .now }
    var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// Runs once the code is known to be a live stop, before the first poll.
    var onStart: @Sendable () -> Void = {}

    func wait(for code: WaitCode) async -> (WaitEnding, Duration) {
        let started = monotonic()
        guard let ask = WaitWatch.ask(for: code, in: await ledger.rows(now: clock())) else {
            return (.unknownCode, .zero)
        }
        onStart()
        var stream: UUID?
        var cursor: UInt64?
        while true {
            let state = WaitWatch.state(of: ask, in: await ledger.rows(now: clock()))
            if state.isFinal { return (.finished(state), monotonic() - started) }
            let left = limit - (monotonic() - started)
            guard left > .zero else { return (.stillWaiting, monotonic() - started) }
            let waitMs = min(Self.pollWaitMs, max(1, Int(left / .milliseconds(1))))
            let pollStart = monotonic()
            switch await events.poll(EventsParams(stream: stream, after: cursor, waitMs: waitMs)) {
            case .events(let reply):
                // A new stream after one we saw: rvd restarted and forgot
                // the code. The ledger cannot know that.
                if let seen = stream, seen != reply.stream {
                    return (.finished(.rvdRestarted), monotonic() - started)
                }
                stream = reply.stream
                cursor = reply.cursor
                // An answer at once with nothing in it: rvd is at its
                // waiter cap. Back off instead of spinning.
                if reply.events.isEmpty, monotonic() - pollStart < .milliseconds(50) {
                    await sleep(.milliseconds(Self.pollWaitMs))
                }
            case .unavailable:
                await sleep(.milliseconds(Self.pollWaitMs))
            }
        }
    }
}
