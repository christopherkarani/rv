#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVHistory

/// The week's MCP calls for a screen that stays open: read once, then only
/// what the log gained since, so looking again every second costs nothing
/// while no agent is calling anything.
struct MCPActivityFeed {
    private let ledger: AuditLedger
    private let url: URL
    private var events: [AuditEvent] = []
    /// How much of the file has been read, and which file that was.
    private var offset = 0
    private var inode: UInt64 = 0

    /// The most one look reads. A log that grew by more is read afresh.
    static let maximumGain = 1 << 20

    init(configDirectory: URL) {
        ledger = AuditLedger(configDirectory: configDirectory)
        url = configDirectory.appendingPathComponent(AuditLedger.Source.audit.rawValue, isDirectory: false)
    }

    mutating func look(now: Date) -> MCPActivity {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return MCPActivity.read(events, now: now) }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return MCPActivity.read(events, now: now) }
        let size = Int(info.st_size)
        if inode != UInt64(info.st_ino) || size < offset || size - offset > Self.maximumGain {
            // Sized before the read, so a line written meanwhile is read
            // twice rather than never; `gained` drops the second copy.
            events = ledger.events(AuditFilter(since: now.addingTimeInterval(-7 * 86_400), kinds: [AuditEventKind.mcpCall.rawValue]))
            (offset, inode) = (size, UInt64(info.st_ino))
        } else if size > offset {
            gained(fd, to: size)
        }
        return MCPActivity.read(events, now: now)
    }

    private mutating func gained(_ fd: Int32, to size: Int) {
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard (try? handle.seek(toOffset: UInt64(offset))) != nil,
            let bytes = try? handle.read(upToCount: size - offset)
        else { return }
        // Half a line waits for its other half.
        guard let end = bytes.lastIndex(of: 10) else { return }
        offset += bytes.distance(from: bytes.startIndex, to: end) + 1
        for line in String(decoding: bytes[...end], as: UTF8.self).split(separator: "\n") {
            guard let event = AuditLedger.event(fromLine: line, source: .audit), event.kind == .mcpCall,
                events.suffix(64).contains(where: { $0.chainHead == event.chainHead }) == false
            else { continue }
            events.append(event)
        }
    }
}
