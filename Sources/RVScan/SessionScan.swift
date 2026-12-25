import Foundation
import RVDomain

/// A deny finding (or later dedupe group) from session forensics.
public struct ScanFinding: Sendable, Equatable {
    public var host: ScanHostID
    public var sessionID: SessionID?
    public var sourcePath: String
    public var occurredAt: Date?
    public var ruleID: RuleID
    public var packID: PackID { ruleID.pack }
    public var matchingView: MatchingView
    public var count: Int
    public var lastSeen: Date?

    public init(
        host: ScanHostID,
        sessionID: SessionID? = nil,
        sourcePath: String,
        occurredAt: Date? = nil,
        ruleID: RuleID,
        matchingView: MatchingView,
        count: Int = 1,
        lastSeen: Date? = nil
    ) {
        self.host = host
        self.sessionID = sessionID
        self.sourcePath = sourcePath
        self.occurredAt = occurredAt
        self.ruleID = ruleID
        self.matchingView = matchingView
        self.count = count
        self.lastSeen = lastSeen
    }
}

/// Deny findings plus walk/extract counters. Setup nudge is CLI-only (T9).
public struct ScanReport: Sendable, Equatable {
    public var findings: [ScanFinding]
    public var warnings: [ScanWarning]
    public var filesScanned: Int
    /// Sessions left unread because they ended before the time window.
    public var olderFilesSkipped: Int
    /// Shell commands in the files that were read, whatever their age.
    public var eventsExtracted: Int

    public init(
        findings: [ScanFinding] = [],
        warnings: [ScanWarning] = [],
        filesScanned: Int = 0,
        olderFilesSkipped: Int = 0,
        eventsExtracted: Int = 0
    ) {
        self.findings = findings
        self.warnings = warnings
        self.filesScanned = filesScanned
        self.olderFilesSkipped = olderFilesSkipped
        self.eventsExtracted = eventsExtracted
    }
}

/// Injected clock and scan inputs. The scan core must not read the wall clock.
public struct SessionScanRequest: Sendable, Equatable {
    public var home: ScanHome
    public var now: Date
    public var rootPath: String?
    public var includeGlobs: [String]
    public var hostFilter: ScanHostID?
    public var timeWindow: ScanTimeWindow
    public var packIDs: [PackID]
    /// When true, each deny is reported instead of grouped.
    public var reportsEveryEvent: Bool
    public var bounds: ScanBounds

    public init(
        home: ScanHome,
        now: Date,
        rootPath: String? = nil,
        includeGlobs: [String] = [],
        hostFilter: ScanHostID? = nil,
        timeWindow: ScanTimeWindow = .default,
        packIDs: [PackID] = dayOnePackIDs,
        reportsEveryEvent: Bool = false,
        bounds: ScanBounds = .default
    ) {
        self.home = home
        self.now = now
        self.rootPath = rootPath
        self.includeGlobs = includeGlobs
        self.hostFilter = hostFilter
        self.timeWindow = timeWindow
        self.packIDs = packIDs
        self.reportsEveryEvent = reportsEveryEvent
        self.bounds = bounds
    }
}

/// Failures from `SessionScan.run`. Nil `rootPath` is known-host-roots mode, not an error.
public enum SessionScanError: Error, Sendable, Equatable {
    case pathNotFound(String)
    case listingFailed(String)
    case includeGlobRequiresPath
    case packsUnavailable
    /// A recognized (non-glob) store failed fail-closed extraction.
    case unreadableStore(sourcePath: String)
    /// A recognized store opened but its query could not be prepared
    /// (SQLite schema drift, e.g. a missing table).
    case prepareFailed(sourcePath: String)
}

/// Session-forensics entry: walk, extract, classify, time-window, dedupe.
public struct SessionScan: Sendable {
    public init() {}

    public func run(
        _ request: SessionScanRequest,
        fileManager: FileManager = .default
    ) throws(SessionScanError) -> SessionScanResult {
        if request.includeGlobs.isEmpty == false, request.rootPath == nil {
            throw SessionScanError.includeGlobRequiresPath
        }

        let selected = SessionScanAdapters.adapters(for: request.hostFilter)
        let walker = DirectoryWalker(bounds: request.bounds)
        var warnings: [ScanWarning] = []
        var candidates: [ExtractCandidate] = []
        var filesScanned = 0
        let staleSessions = StaleSessions(window: request.timeWindow, now: request.now)
        var older: [(url: URL, adapter: any SessionStoreAdapter)] = []
        var olderFilesSkipped = 0

        if let rootPath = request.rootPath {
            let root = URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else {
                throw SessionScanError.pathNotFound(rootPath)
            }
            let walk = try walkMapped(walker: walker, root: root, fileManager: fileManager) { url, modified in
                let recognized = selected.filter { $0.recognizes(fileURL: url) }
                if recognized.isEmpty {
                    // An unknown layout has no last line to trust, so its age is not asked.
                    return matchesIncludeGlob(fileURL: url, scanRoot: root, patterns: request.includeGlobs)
                        ? .read : .ignored
                }
                return staleSessions?.isStale(url, modified: modified, adapters: recognized) == true ? .stale : .read
            }
            warnings.append(contentsOf: walk.warnings)
            filesScanned = walk.filesVisited - walk.staleURLs.count
            olderFilesSkipped = walk.staleURLs.count
            for fileURL in walk.staleURLs {
                for adapter in selected where adapter.recognizes(fileURL: fileURL) {
                    older.append((fileURL, adapter))
                }
            }
            for fileURL in walk.fileURLs {
                let recognized = selected.filter { $0.recognizes(fileURL: fileURL) }
                if recognized.isEmpty {
                    for adapter in selected {
                        candidates.append(
                            ExtractCandidate(url: fileURL, adapter: adapter, includeGlobOnly: true)
                        )
                    }
                    continue
                }
                for adapter in recognized {
                    candidates.append(
                        ExtractCandidate(url: fileURL, adapter: adapter, includeGlobOnly: false)
                    )
                }
            }
        } else {
            for adapter in selected {
                for root in adapter.roots(home: request.home) {
                    var isDirectory: ObjCBool = false
                    guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory),
                          isDirectory.boolValue
                    else {
                        continue
                    }
                    let walk = try walkMapped(walker: walker, root: root, fileManager: fileManager) { url, modified in
                        guard adapter.recognizes(fileURL: url) else { return .ignored }
                        return staleSessions?.isStale(url, modified: modified, adapters: [adapter]) == true
                            ? .stale : .read
                    }
                    warnings.append(contentsOf: walk.warnings)
                    filesScanned += walk.filesVisited - walk.staleURLs.count
                    olderFilesSkipped += walk.staleURLs.count
                    older.append(contentsOf: walk.staleURLs.map { ($0, adapter) })
                    for fileURL in walk.fileURLs {
                        candidates.append(
                            ExtractCandidate(url: fileURL, adapter: adapter, includeGlobOnly: false)
                        )
                    }
                }
            }
        }

        let resolver = fileInstantResolver()
        let cutoff = request.timeWindow.cutoff(now: request.now)
        var events: [ExtractedEvent] = []
        var eventsExtracted = 0
        var eventHosts: Set<ScanHostID> = []
        for candidate in candidates {
            let (data, warning) = ScanWALOverlay.applied(
                to: fileManager.contents(atPath: candidate.url.path) ?? Data(),
                path: candidate.url.path,
                maxBytes: Int64(request.bounds.maxFileBytes),
                fileManager: fileManager
            )
            if let warning, warnings.contains(warning) == false { warnings.append(warning) }
            do {
                let extracted = try candidate.adapter.extract(fileURL: candidate.url, data: data)
                eventsExtracted += extracted.count
                eventHosts.formUnion(extracted.map(\.host))
                guard let cutoff else {
                    events.append(contentsOf: extracted)
                    continue
                }
                // Before the packs run, not after: a finding's instant is its event's.
                let fileInstant = extracted.contains { $0.occurredAt == nil }
                    ? resolver.fileModificationTime(candidate.url.path) : nil
                events.append(
                    contentsOf: extracted.filter { event in
                        (event.occurredAt ?? fileInstant).map { $0 >= cutoff } ?? false
                    }
                )
            } catch ScanStoreError.prepareFailed {
                // Same glob-only pass as below: unknown layouts must not
                // abort the scan when another adapter can still extract.
                if candidate.includeGlobOnly { continue }
                throw SessionScanError.prepareFailed(sourcePath: candidate.url.path)
            } catch {
                // Glob-only files are unknown layouts: a fail-closed adapter
                // (SQLite or JSONL) must not abort the scan when another adapter
                // can still extract.
                if candidate.includeGlobOnly { continue }
                throw SessionScanError.unreadableStore(sourcePath: candidate.url.path)
            }
        }

        let classify: ScanClassify
        do {
            classify = try ScanClassify(enabledPacks: request.packIDs)
        } catch ScanClassifyError.packsUnavailable {
            throw SessionScanError.packsUnavailable
        } catch {
            // Unreachable: the initializer is untyped but throws only
            // `ScanClassifyError.packsUnavailable`.
            throw SessionScanError.packsUnavailable
        }
        let findings = ScanDedupe.grouped(
            classify.classify(events),
            reportsEveryEvent: request.reportsEveryEvent,
            resolver: resolver
        )

        return SessionScanResult(
            report: ScanReport(
                findings: findings,
                warnings: warnings,
                filesScanned: filesScanned,
                olderFilesSkipped: olderFilesSkipped,
                eventsExtracted: eventsExtracted
            ),
            eventHosts: eventHosts.union(hostsSeen(in: older, besides: eventHosts, fileManager: fileManager))
        )
    }
}

/// Hosts that ran a command only in sessions too old to report, so the setup
/// nudge still knows them. Reads each host's few newest and stops at the first
/// command; one that cannot be read says nothing.
private func hostsSeen(
    in older: [(url: URL, adapter: any SessionStoreAdapter)],
    besides known: Set<ScanHostID>,
    fileManager: FileManager
) -> Set<ScanHostID> {
    var seen: Set<ScanHostID> = []
    var tries: [ScanHostID: Int] = [:]
    for (url, adapter) in older {
        let host = adapter.host
        guard known.contains(host) == false, seen.contains(host) == false, tries[host, default: 0] < 3
        else { continue }
        tries[host, default: 0] += 1
        let data = fileManager.contents(atPath: url.path) ?? Data()
        if let events = try? adapter.extract(fileURL: url, data: data), events.isEmpty == false {
            seen.insert(host)
        }
    }
    return seen
}

private func walkMapped(
    walker: DirectoryWalker,
    root: URL,
    fileManager: FileManager,
    use: (URL, Date?) -> WalkedFileUse
) throws(SessionScanError) -> DirectoryWalkResult {
    do {
        return try walker.walk(at: root, fileManager: fileManager, use: use)
    } catch DirectoryWalkError.listingFailed(let path) {
        throw SessionScanError.listingFailed(path)
    } catch {
        // Unreachable: `walk` is untyped but throws only
        // `DirectoryWalkError.listingFailed`.
        throw SessionScanError.listingFailed(root.path)
    }
}

private struct ExtractCandidate {
    var url: URL
    var adapter: any SessionStoreAdapter
    var includeGlobOnly: Bool
}

private func fileInstantResolver() -> ScanFindingInstantResolver {
    ScanFindingInstantResolver { path in
        let url = URL(fileURLWithPath: path)
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        return values?.contentModificationDate
    }
}
