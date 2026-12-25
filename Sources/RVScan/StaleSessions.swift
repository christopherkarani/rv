import Foundation
import RVDomain

/// What the end of a store says about when its last event happened.
public enum ScanTailInstant: Sendable, Equatable {
    /// The last line that carries a time carries this one.
    case at(Date)
    /// Readable, but this host writes no time: its events take the file's.
    case fileTime
    /// The end alone does not say. Only reading the whole store does.
    case unknown
}

/// Tells which stores ended before the time window, so a scan can leave them
/// unread. Every doubt answers "not stale", and the store is read in full.
struct StaleSessions {
    static let tailBytes: UInt64 = 65_536

    /// A day before the window opens. The slack covers a file time and an
    /// event time that come from clocks slightly apart.
    let cutoff: Date

    /// Nil for `.all`: nothing is too old.
    init?(window: ScanTimeWindow, now: Date) {
        guard let opens = window.cutoff(now: now) else { return nil }
        cutoff = opens.addingTimeInterval(-86_400)
    }

    /// The file's own time is not enough: a copied, restored or synced file
    /// can carry one older than its events. Its last lines must agree.
    func isStale(_ url: URL, modified: Date?, adapters: [any SessionStoreAdapter]) -> Bool {
        guard let modified, modified < cutoff,
              let tail = Self.tail(of: url)
        else { return false }
        return adapters.allSatisfy { adapter in
            switch adapter.lastInstant(inTail: tail) {
            case .at(let last): last < cutoff
            case .fileTime: true
            case .unknown: false
            }
        }
    }

    /// The whole lines in the last `tailBytes`. Nil when they cannot be read.
    private static func tail(of url: URL) -> Data? {
        guard let handle = FileHandle(forReadingAtPath: url.path) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return nil }
        let start = end > tailBytes ? end - tailBytes : 0
        guard (try? handle.seek(toOffset: start)) != nil,
              let bytes = try? handle.read(upToCount: Int(tailBytes))
        else { return nil }
        guard start > 0 else { return bytes }
        guard let newline = bytes.firstIndex(of: UInt8(ascii: "\n")) else { return nil }
        return Data(bytes[bytes.index(after: newline)...])
    }
}

extension SessionStoreAdapter {
    /// A database has no last line, and a store this scan knows nothing about
    /// is read in full.
    public func lastInstant(inTail tail: Data) -> ScanTailInstant { .unknown }
}

extension ScanJSONLEngine {
    /// The time on the last line that has one, by the host's own `instant`.
    /// `untimed` is the answer when lines parse and none has a time.
    static func lastInstant(
        inTail tail: Data,
        untimed: ScanTailInstant,
        instant: (JSONValue) -> Date?
    ) -> ScanTailInstant {
        var sawJSON = false
        for line in byteLines(in: tail).reversed() {
            guard let object = parseObject(line) else { continue }
            sawJSON = true
            if let last = instant(object) { return .at(last) }
        }
        return sawJSON ? untimed : .unknown
    }
}
