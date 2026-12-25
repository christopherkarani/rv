import Foundation
import RVDomain
import RVPolicy
import Synchronization

/// In-memory admission evidence. The shell records the final outcome before
/// it returns, so the snapshot always holds the event; a failed file append
/// is diagnosed on stderr by `appendAdmissionEvent` instead of vanishing.
public final class RuntimeAdmissionEvidence: Sendable {
    private let events = Mutex<[RuntimeAdmissionEvent]>([])
    private let file: URL?

    public init(appendingTo file: URL? = nil) {
        self.file = file
    }

    /// `$HOME/.config/rv/runtime-admission.jsonl`, beside the session start log.
    public static func productionFile() -> URL? {
        HomeDirectory.processConfigDirectory()?
            .appendingPathComponent("runtime-admission.jsonl", isDirectory: false)
    }

    public func record(_ event: RuntimeAdmissionEvent) {
        events.withLock { $0.append(event) }
        if let file {
            var stamped = event
            stamped.recordedAt = Date().timeIntervalSince1970
            appendAdmissionEvent(stamped, to: file)
        }
    }

    public func snapshot() -> [RuntimeAdmissionEvent] {
        events.withLock { $0 }
    }
}
