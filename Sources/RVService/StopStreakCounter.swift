import Foundation
import RVDomain
import RVHooks
import Synchronization

/// B5: how many of one agent session's tries one rule has stopped, in
/// rvd's memory.
///
/// A stop counts when it lands within `window` of the previous stop under
/// the same key; a longer quiet starts the count again. Nothing is written to disk
/// and nothing here decides a verdict: the count only adds the third-try
/// note to the third and later stops. Bounded: past
/// `maximumKeys` (host, session and rule) the least recently stopped one is
/// forgotten.
package final class StopStreakCounter: Sendable {
    package static let shared = StopStreakCounter()

    package static let window = StopStreaks.window
    package static let maximumKeys = StopStreaks.maximumKeys

    private let streaks = Mutex(StopStreaks())

    package init() {}

    /// Counts one stop for `key` at `now` and returns the streak, this
    /// stop included.
    package func record(_ key: StopStreakKey, now: Date) -> Int {
        streaks.withLock { $0.record(key, now: now) }
    }
}

/// The streaks themselves: a pure value, so the rules above are checked
/// without a lock (`StopStreakLawTests`).
struct StopStreaks: Sendable, Equatable {
    static let window: TimeInterval = 10 * 60
    static let maximumKeys = 512

    struct Streak: Sendable, Equatable {
        var count: Int
        var last: Date
    }

    private(set) var streaks: [StopStreakKey: Streak] = [:]

    /// Counts one stop for `key` at `now` and returns the streak, this
    /// stop included. A gap longer than `window` starts again at 1; past
    /// `maximumKeys` the least recently stopped key is forgotten.
    mutating func record(_ key: StopStreakKey, now: Date) -> Int {
        var streak = streaks[key].flatMap { now.timeIntervalSince($0.last) <= Self.window ? $0 : nil }
            ?? Streak(count: 0, last: now)
        streak.count += 1
        streak.last = now
        streaks[key] = streak
        if streaks.count > Self.maximumKeys,
           let oldest = streaks.min(by: { $0.value.last < $1.value.last })?.key {
            streaks.removeValue(forKey: oldest)
        }
        return streak.count
    }
}
