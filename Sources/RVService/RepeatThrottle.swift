import Foundation

/// At most one go per `interval`: a pure rule for a lock to hold.
/// A clock that went back lets the next go through rather than block it
/// until the old time comes round again.
struct RepeatThrottle: Sendable, Equatable {
    let interval: TimeInterval
    private(set) var last: Date?

    init(interval: TimeInterval) {
        self.interval = interval
    }

    /// True, and counted, when `now` is `interval` or more past the last
    /// go (or the first, or before the last).
    mutating func due(now: Date) -> Bool {
        if let last, now >= last, now.timeIntervalSince(last) < interval { return false }
        last = now
        return true
    }
}
