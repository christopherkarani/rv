import Foundation
import RVDomain

/// Default session-scan time filter (REQ-004). `.all` skips the lookback.
public enum ScanTimeWindow: Sendable, Equatable {
    case lastDays(UInt)
    case all

    public static let defaultDayCount: UInt = 7
    public static let `default` = lastDays(defaultDayCount)

    /// The oldest instant in the window. Nil for `.all`.
    func cutoff(now: Date) -> Date? {
        guard case .lastDays(let dayCount) = self else { return nil }
        return now.addingTimeInterval(-TimeInterval(dayCount) * 86_400)
    }
}

/// Resolves a finding's instant for time-window checks. Nil `occurredAt` falls back to file mtime.
public struct ScanFindingInstantResolver: Sendable {
    public var fileModificationTime: @Sendable (String) -> Date?

    public init(fileModificationTime: @escaping @Sendable (String) -> Date? = { _ in nil }) {
        self.fileModificationTime = fileModificationTime
    }

    public func instant(for finding: ScanFinding) -> Date? {
        finding.lastSeen ?? finding.occurredAt ?? fileModificationTime(finding.sourcePath)
    }
}

extension ScanTimeWindow {
    public func filter(
        _ findings: [ScanFinding],
        now: Date,
        resolver: ScanFindingInstantResolver = ScanFindingInstantResolver()
    ) -> [ScanFinding] {
        guard let cutoff = cutoff(now: now) else { return findings }
        return findings.filter { finding in
            guard let instant = resolver.instant(for: finding) else { return false }
            return instant >= cutoff
        }
    }
}
