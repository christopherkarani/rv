import Foundation
import Synchronization
import Testing
import RVDomain
@testable import RVIPC

/// `LiveEventFeed` against a scripted rvd: cursor, reconnect, skew,
/// backpressure and cancellation, with a clock the test controls.
///
/// Every wait here is bounded (`eventually`, `value(of:)`) and the suite has
/// a time limit, so a feed that never ends fails the test it hung in, by
/// name, instead of stalling the whole RVIPCTests product until CI's
/// watchdog kills it (Linux CI, 2026-12-09: no test named).
@Suite(.timeLimit(.minutes(1)))
struct LiveEventFeedTests {
    private let first = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private let second = UUID(uuidString: "66666666-7777-8888-9999-000000000000")!

    private func decision(_ sequence: UInt64, _ command: String = "git status") -> LiveEvent {
        LiveEvent(sequence: sequence, atMs: 1_700_000_000_000 + Int64(sequence),
                  payload: .decision(LiveDecision(verdict: .allowed, host: .claude, tool: .bash, command: command)))
    }

    private func feed(
        _ source: ScriptedPolls, start: LiveFeedStart = .now, clock: TestClock = TestClock()
    ) -> LiveEventFeed<ScriptedPolls> {
        LiveEventFeed(source: source, start: start, pacing: LiveFeedPacing(), clock: clock.feedClock)
    }

    /// Reads `count` updates (fewer if the feed ends first).
    private func take(_ count: Int, from feed: LiveEventFeed<ScriptedPolls>) async -> [LiveFeedUpdate] {
        var updates: [LiveFeedUpdate] = []
        var iterator = feed.makeAsyncIterator()
        while updates.count < count, let update = await iterator.next() { updates.append(update) }
        return updates
    }

    @Test func eventsArriveInOrderAndTheCursorIsEchoed() async {
        let source = ScriptedPolls([
            .reply(EventsReply(stream: first, cursor: 2, events: [decision(1), decision(2)])),
            .reply(EventsReply(stream: first, cursor: 3, events: [decision(3)])),
        ])
        let updates = await take(4, from: feed(source))
        #expect(updates == [.link(.live), .event(decision(1)), .event(decision(2)), .event(decision(3))])
        let params = source.params
        #expect(params.first == EventsParams(stream: nil, after: nil, waitMs: EventsParams.maxWaitMs))
        #expect(params.dropFirst().first == EventsParams(stream: first, after: 2, waitMs: EventsParams.maxWaitMs))
    }

    @Test func oldestRetainedStartsAtZero() async {
        let source = ScriptedPolls([.reply(EventsReply(stream: first, cursor: 1, events: [decision(1)]))])
        _ = await take(2, from: feed(source, start: .oldestRetained))
        #expect(source.params.first?.after == 0)
        #expect(source.params.first?.stream == nil)
    }

    /// `missed` and `resync` come before the events they precede; the
    /// first reply's resync is not news (the reader just started).
    @Test func missedAndResyncPrecedeTheirEvents() async {
        let source = ScriptedPolls([
            .reply(EventsReply(stream: first, cursor: 1, resync: true, events: [decision(1)])),
            .reply(EventsReply(stream: first, cursor: 9, missed: 7, events: [decision(9)])),
            .reply(EventsReply(stream: second, cursor: 1, resync: true, events: [decision(1, "ls")])),
        ])
        let updates = await take(6, from: feed(source))
        #expect(updates == [
            .link(.live), .event(decision(1)),
            .missed(7), .event(decision(9)),
            .resync, .event(decision(1, "ls")),
        ])
    }

    /// A duplicated or replayed reply never delivers an event twice, and
    /// never moves the cursor back.
    @Test func aReplayedReplyRepeatsNothing() async {
        let reply = EventsReply(stream: first, cursor: 2, events: [decision(1), decision(2)])
        let source = ScriptedPolls([
            .reply(reply), .reply(reply),
            .reply(EventsReply(stream: first, cursor: 3, events: [decision(2), decision(3)])),
        ])
        let updates = await take(4, from: feed(source))
        #expect(updates == [.link(.live), .event(decision(1)), .event(decision(2)), .event(decision(3))])
        #expect(source.params.map(\.after) == [nil, 2, 2])
    }

    /// rvd down: one `down`, backoff that doubles to its cap, then `live`
    /// and the restarted rvd's resync. The old cursor is still offered.
    @Test func reconnectsWithBackoffAfterRvdGoesAway() async {
        let clock = TestClock()
        let source = ScriptedPolls(
            [.reply(EventsReply(stream: first, cursor: 4, events: [decision(4)]))]
                + Array(repeating: .failed("connect"), count: 7)
                + [.reply(EventsReply(stream: second, cursor: 1, resync: true, events: [decision(1)]))])
        let updates = await take(6, from: feed(source, clock: clock))
        #expect(updates == [
            .link(.live), .event(decision(4)),
            .link(.down("connect")),
            .link(.live), .resync, .event(decision(1)),
        ])
        #expect(clock.sleeps == [
            .milliseconds(250), .milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(5), .seconds(5),
        ])
        #expect(source.params.last == EventsParams(stream: first, after: 4, waitMs: EventsParams.maxWaitMs))
    }

    /// An rvd from before `events`: reported once, asked again later, and
    /// a newer rvd that replaces it is picked up.
    @Test func anOldRvdIsUnsupportedThenUpgraded() async {
        let clock = TestClock()
        let source = ScriptedPolls([
            .unsupported, .unsupported,
            .reply(EventsReply(stream: first, cursor: 1, events: [decision(1)])),
        ])
        let updates = await take(3, from: feed(source, clock: clock))
        #expect(updates == [.link(.unsupported), .link(.live), .event(decision(1))])
        #expect(clock.sleeps == [.seconds(30), .seconds(30)])
    }

    @Test func aSkewedHelloIsAskedAgainLater() async {
        let clock = TestClock()
        let source = ScriptedPolls([
            .skewed, .failed("reset"), .skewed,
            .reply(EventsReply(stream: first, cursor: 0, events: [])),
        ])
        let updates = await take(4, from: feed(source, clock: clock))
        #expect(updates == [.link(.skewed), .link(.down("reset")), .link(.skewed), .link(.live)])
        #expect(clock.sleeps == [.seconds(30), .milliseconds(250), .seconds(30)])
    }

    @Test func aNonOwnerFeedEnds() async {
        let source = ScriptedPolls([.refused, .reply(EventsReply(stream: first, cursor: 1, events: [decision(1)]))])
        let updates = await take(10, from: feed(source))
        #expect(updates == [.link(.refused)])
        #expect(source.params.count == 1)
    }

    /// An empty reply that came at once (rvd at its waiter cap) pauses
    /// before the next poll; one that waited the full wait does not.
    @Test func anEarlyEmptyReplyPausesInsteadOfSpinning() async {
        let clock = TestClock()
        let empty = LiveEventsPollResult.reply(EventsReply(stream: first, cursor: 0, events: []))
        let source = ScriptedPolls([empty, empty, .reply(EventsReply(stream: first, cursor: 1, events: [decision(1)]))],
                                   pollTakes: [.zero, .seconds(5), .zero], clock: clock)
        _ = await take(2, from: feed(source, clock: clock))
        #expect(clock.sleeps == [.seconds(1)])
        #expect(source.params.count == 3)
    }

    /// Backpressure: the feed polls only when its reader asks. A reader
    /// that stops reading leaves rvd alone; rvd's ring answers for it.
    @Test func aSlowReaderMakesNoPollsAhead() async {
        let source = ScriptedPolls([
            .reply(EventsReply(stream: first, cursor: 3, events: [decision(1), decision(2), decision(3)])),
            .reply(EventsReply(stream: first, cursor: 4, events: [decision(4)])),
        ])
        var iterator = feed(source).makeAsyncIterator()
        _ = await iterator.next()
        _ = await iterator.next()
        #expect(source.params.count == 1)
        _ = await iterator.next()
        _ = await iterator.next()
        #expect(source.params.count == 1)
        _ = await iterator.next()
        #expect(source.params.count == 2)
    }

    /// Cancelling the reader ends the feed at once, even while rvd holds
    /// the poll open.
    @Test func cancellingMidPollEndsTheFeedAtOnce() async throws {
        let source = ScriptedPolls([], hangWhenEmpty: true)
        defer { source.releaseHung() }
        let reader = Task { await take(1, from: feed(source)) }
        try #require(await eventually { !source.params.isEmpty }, "the feed never polled")
        let started = ContinuousClock.now
        reader.cancel()
        let updates = try #require(await value(of: reader), "a cancelled feed did not end")
        #expect(updates.isEmpty)
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test func cancellingDuringABackoffEndsTheFeed() async throws {
        let clock = TestClock(sleepsForReal: true)
        let source = ScriptedPolls([.failed("connect")])
        let reader = Task { await take(3, from: feed(source, clock: clock)) }
        try #require(await eventually { !clock.sleeps.isEmpty }, "the feed never backed off")
        reader.cancel()
        let updates = try #require(await value(of: reader), "a feed cancelled in its backoff did not end")
        #expect(updates == [.link(.down("connect"))])
        #expect(source.params.count == 1)
    }

    @Test func aCancelledReaderNeverPolls() async throws {
        let source = ScriptedPolls([.reply(EventsReply(stream: first, cursor: 1, events: [decision(1)]))])
        let reader = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await take(1, from: feed(source))
        }
        let updates = try #require(await value(of: reader), "a cancelled reader's feed did not end")
        #expect(updates.isEmpty)
        #expect(source.params.isEmpty)
    }

    /// Cancellation reaches the poll itself: opening and closing feeds in
    /// a loop leaves no polls running (each one would hold an rvd waiter).
    @Test func openCloseLoopsLeaveNoPollsBehind() async throws {
        let source = CancellablePolls()
        for round in 0..<20 {
            // Read the count before the reader exists. Its poll can start
            // on another thread before this line runs; a count read after
            // that waits for an increment that never comes (the poll parks
            // until cancelled, and nothing cancels it). That wait hung the
            // Linux CI job (main, 2026-12-09).
            let started = source.started
            let reader = Task {
                var iterator = LiveEventFeed(source: source, start: .now, pacing: LiveFeedPacing()).makeAsyncIterator()
                return await iterator.next()
            }
            try #require(await eventually { source.started > started }, "round \(round): the feed never polled")
            reader.cancel()
            let update = try #require(await value(of: reader), "round \(round): a cancelled feed did not end")
            #expect(update == nil)
        }
        _ = await eventually(within: .seconds(5)) { source.inFlight == 0 }
        #expect(source.started == 20)
        #expect(source.inFlight == 0)
    }

    /// A reply of only duplicates that comes back early queues nothing new,
    /// so the feed pauses as it does for an empty one instead of spinning.
    @Test func anEarlyAllDuplicateReplyPauses() async {
        let clock = TestClock()
        let one = LiveEventsPollResult.reply(EventsReply(stream: first, cursor: 1, events: [decision(1)]))
        let source = ScriptedPolls(
            [one, one, .reply(EventsReply(stream: first, cursor: 2, events: [decision(2)]))],
            pollTakes: [.seconds(5), .zero, .zero], clock: clock)
        let updates = await take(3, from: feed(source, clock: clock))
        #expect(updates == [.link(.live), .event(decision(1)), .event(decision(2))])
        #expect(clock.sleeps == [.seconds(1)])
    }

    @Test func backoffDoublesToItsCap() {
        let pacing = LiveFeedPacing(firstBackoff: .milliseconds(100), maxBackoff: .milliseconds(700))
        #expect((1...6).map { pacing.backoff(attempt: $0) } == [
            .milliseconds(100), .milliseconds(200), .milliseconds(400),
            .milliseconds(700), .milliseconds(700), .milliseconds(700),
        ])
    }

    /// The state machine alone: an unknown event kind still moves the
    /// cursor (the open set of `LiveEventPayload`).
    @Test func anUnknownKindIsDeliveredAndMovesTheCursor() {
        var reader = LiveFeedReader(start: .now, pacing: LiveFeedPacing())
        #expect(reader.nextStep() == .poll(EventsParams(waitMs: EventsParams.maxWaitMs)))
        let unknown = LiveEvent(sequence: 5, atMs: 0, payload: .unknown(kind: "proposal"))
        reader.absorb(.reply(EventsReply(stream: first, cursor: 5, events: [unknown])), elapsed: .seconds(5))
        #expect(reader.nextStep() == .deliver(.link(.live)))
        #expect(reader.nextStep() == .deliver(.event(unknown)))
        #expect(reader.nextStep() == .poll(EventsParams(stream: first, after: 5, waitMs: EventsParams.maxWaitMs)))
    }
}

// MARK: - Doubles

/// A test clock: `now` advances only by what polls and sleeps take; sleeps
/// are recorded and return at once unless `sleepsForReal`.
private final class TestClock: Sendable {
    private let state = Mutex<(now: Duration, sleeps: [Duration])>((.zero, []))
    private let sleepsForReal: Bool

    init(sleepsForReal: Bool = false) {
        self.sleepsForReal = sleepsForReal
    }

    var sleeps: [Duration] { state.withLock { $0.sleeps } }

    func advance(_ by: Duration) {
        state.withLock { $0.now += by }
    }

    var feedClock: LiveFeedClock {
        LiveFeedClock(
            now: { self.state.withLock { $0.now } },
            sleep: { delay in
                self.state.withLock {
                    $0.sleeps.append(delay)
                    $0.now += delay
                }
                if self.sleepsForReal {
                    await parkUntilCancelled()
                    try Task.checkCancellation()
                } else {
                    try Task.checkCancellation()
                }
            })
    }
}

/// rvd's answers, served in order. With the script used up it answers
/// `refused` (which ends the feed), or parks the poll until released
/// (`hangWhenEmpty`).
private final class ScriptedPolls: LiveEventsPolling, Sendable {
    private let state: Mutex<(script: [LiveEventsPollResult], takes: [Duration], seen: [EventsParams])>
    private let hangWhenEmpty: Bool
    private let clock: TestClock?
    /// Parked polls, and whether `releaseHung` came (a poll that parks
    /// after the release must not wait for a second one).
    private let hung = Mutex<(parked: [CheckedContinuation<Void, Never>], released: Bool)>(([], false))

    init(_ script: [LiveEventsPollResult], pollTakes: [Duration] = [], clock: TestClock? = nil,
         hangWhenEmpty: Bool = false) {
        state = Mutex((script, pollTakes, []))
        self.hangWhenEmpty = hangWhenEmpty
        self.clock = clock
    }

    var params: [EventsParams] { state.withLock { $0.seen } }

    /// Resumes every parked poll, and any that parks later at once. The
    /// test can see a poll (`params`) before that poll has parked.
    func releaseHung() {
        let parked = hung.withLock { hung in
            hung.released = true
            defer { hung.parked.removeAll() }
            return hung.parked
        }
        for continuation in parked { continuation.resume() }
    }

    func pollLiveEvents(_ params: EventsParams) async -> LiveEventsPollResult {
        let (next, take) = state.withLock { state -> (LiveEventsPollResult?, Duration) in
            state.seen.append(params)
            let take = state.takes.isEmpty ? Duration.seconds(5) : state.takes.removeFirst()
            return (state.script.isEmpty ? nil : state.script.removeFirst(), take)
        }
        clock?.advance(take)
        if let next { return next }
        if hangWhenEmpty {
            await withCheckedContinuation { continuation in
                let parked = hung.withLock { hung -> Bool in
                    guard !hung.released else { return false }
                    hung.parked.append(continuation)
                    return true
                }
                if !parked { continuation.resume() }
            }
        }
        return .refused
    }
}

/// Polls that park until cancelled, counting how many are still running.
private final class CancellablePolls: LiveEventsPolling, Sendable {
    private let counts = Mutex((started: 0, inFlight: 0))

    var started: Int { counts.withLock { $0.started } }
    var inFlight: Int { counts.withLock { $0.inFlight } }

    func pollLiveEvents(_ params: EventsParams) async -> LiveEventsPollResult {
        counts.withLock {
            $0.started += 1
            $0.inFlight += 1
        }
        defer { counts.withLock { $0.inFlight -= 1 } }
        await parkUntilCancelled()
        return .refused
    }
}

/// Polls `condition` until it holds; false once `limit` passes or the test
/// is cancelled (its time limit ran out), so no wait here can outlive the
/// test that started it. `pause()` alone swallows cancellation and would
/// spin.
private func eventually(within limit: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while !condition() {
        guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
        await pause()
    }
    return true
}

/// `task`'s value, or nil (and `task` cancelled) if it has not finished
/// within `limit`. Awaiting `task.value` directly does not end when the
/// test is cancelled, so a reader that never finished would hang its test
/// past the suite's time limit.
private func value<T: Sendable>(of task: Task<T, Never>, within limit: Duration = .seconds(10)) async -> T? {
    let slot = ValueSlot<T>()
    Task { slot.fill(await task.value) }
    guard await eventually(within: limit, { slot.value != nil }) else {
        task.cancel()
        return nil
    }
    return slot.value
}

private final class ValueSlot<T: Sendable>: Sendable {
    private let state = Mutex<T?>(nil)

    var value: T? { state.withLock { $0 } }

    func fill(_ value: T) {
        state.withLock { $0 = value }
    }
}

/// Waits a moment off the pool. Not `Task.yield()`: several tests spinning
/// on yield at once can keep a small pool's threads to themselves, and the
/// feeds they wait on never run (the Linux CI runner hung this way).
private func pause() async {
    try? await Task.sleep(for: .milliseconds(1))
}

/// Suspends until the task is cancelled, with no timer: parking on a
/// stream keeps timers out of the fakes.
private func parkUntilCancelled() async {
    let (stream, continuation) = AsyncStream<Void>.makeStream()
    await withTaskCancellationHandler {
        for await _ in stream {}
    } onCancel: {
        continuation.finish()
    }
}
