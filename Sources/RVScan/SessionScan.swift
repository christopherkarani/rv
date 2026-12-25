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
    public var eventsExtracted: Int

    public init(
        findings: [ScanFinding] = [],
        warnings: [ScanWarning] = [],
        filesScanned: Int = 0,
        eventsExtracted: Int = 0
    ) {
        self.findings = findings
        self.warnings = warnings
        self.filesScanned = filesScanned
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

        if let rootPath = request.rootPath {
            let root = URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory),
                  isDirectory.boolValue
            else {
                throw SessionScanError.pathNotFound(rootPath)
            }
            let walk = try walkMapped(walker: walker, root: root, fileManager: fileManager)
            warnings.append(contentsOf: walk.warnings)
            filesScanned = walk.filesVisited
            for fileURL in walk.fileURLs {
                let recognized = selected.filter { $0.recognizes(fileURL: fileURL) }
                if recognized.isEmpty {
                    if matchesIncludeGlob(
                        fileURL: fileURL,
                        scanRoot: root,
                        patterns: request.includeGlobs
                    ) {
                        for adapter in selected {
                            candidates.append(
                                ExtractCandidate(
                                    url: fileURL,
                                    adapter: adapter,
                                    includeGlobOnly: true
                                )
                            )
                        }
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
                    let walk = try walkMapped(walker: walker, root: root, fileManager: fileManager)
                    warnings.append(contentsOf: walk.warnings)
                    filesScanned += walk.filesVisited
                    for fileURL in walk.fileURLs {
                        guard adapter.recognizes(fileURL: fileURL) else { continue }
                        candidates.append(
                            ExtractCandidate(url: fileURL, adapter: adapter, includeGlobOnly: false)
                        )
                    }
                }
            }
        }

        var events: [ExtractedEvent] = []
        events.reserveCapacity(candidates.count)
        for candidate in candidates {
            let (data, warning) = ScanWALOverlay.applied(
                to: fileManager.contents(atPath: candidate.url.path) ?? Data(),
                path: candidate.url.path,
                maxBytes: Int64(request.bounds.maxFileBytes),
                fileManager: fileManager
            )
            if let warning, warnings.contains(warning) == false { warnings.append(warning) }
            do {
                events.append(
                    contentsOf: try candidate.adapter.extract(fileURL: candidate.url, data: data)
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
        let resolver = fileInstantResolver()
        let rawFindings = classify.classify(events)
        let inWindow = request.timeWindow.filter(rawFindings, now: request.now, resolver: resolver)
        let findings = ScanDedupe.grouped(
            inWindow,
            reportsEveryEvent: request.reportsEveryEvent,
            resolver: resolver
        )

        return SessionScanResult(
            report: ScanReport(
                findings: findings,
                warnings: warnings,
                filesScanned: filesScanned,
                eventsExtracted: events.count
            ),
            eventHosts: Set(events.map(\.host))
        )
    }
}

private func walkMapped(
    walker: DirectoryWalker,
    root: URL,
    fileManager: FileManager
) throws(SessionScanError) -> DirectoryWalkResult {
    do {
        return try walker.walk(at: root, fileManager: fileManager)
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
