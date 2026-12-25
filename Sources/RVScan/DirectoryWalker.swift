import Foundation
import RVDomain

public struct ScanWarning: Sendable, Equatable {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

/// Fail-closed when the walk root cannot be listed.
public enum DirectoryWalkError: Error, Sendable, Equatable {
    case listingFailed(String)
}

/// Result of a bounded directory walk (discovery only; no extract).
public struct DirectoryWalkResult: Sendable, Equatable {
    public var fileURLs: [URL]
    public var warnings: [ScanWarning]
    public var filesVisited: Int
    public var bytesAccounted: Int64
    public var skippedOversize: Int
    /// `stale` files, newest first. Counted in `filesVisited`.
    public var staleURLs: [URL]

    public init(
        fileURLs: [URL] = [],
        warnings: [ScanWarning] = [],
        filesVisited: Int = 0,
        bytesAccounted: Int64 = 0,
        skippedOversize: Int = 0,
        staleURLs: [URL] = []
    ) {
        self.fileURLs = fileURLs
        self.warnings = warnings
        self.filesVisited = filesVisited
        self.bytesAccounted = bytesAccounted
        self.skippedOversize = skippedOversize
        self.staleURLs = staleURLs
    }
}

/// What the caller of a walk will do with a file.
public enum WalkedFileUse: Sendable, Equatable {
    /// Read it: listed in `fileURLs`, and its bytes count toward the cap.
    case read
    /// Leave it unread because it is too old: listed in `staleURLs`.
    case stale
    /// Not a file the caller reads. Counted in `filesVisited`, nothing more.
    case ignored
}

/// Walks a tree under `ScanBounds`, emitting structured cap warnings.
public struct DirectoryWalker: Sendable {
    public var bounds: ScanBounds

    public init(bounds: ScanBounds = .default) {
        self.bounds = bounds
    }

    /// `use` gets each file within the size cap and its modification time.
    /// When the files to read hold more than `maxTotalBytes`, the newest are kept.
    public func walk(
        at root: URL,
        fileManager: FileManager = .default,
        use: (URL, Date?) -> WalkedFileUse = { _, _ in .read }
    ) throws -> DirectoryWalkResult {
        let root = root.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else {
            throw DirectoryWalkError.listingFailed(root.path)
        }

        var files: [WalkedFile] = []
        var stale: [WalkedFile] = []
        var warnings: [ScanWarning] = []
        var filesVisited = 0
        var skippedOversize = 0
        var stopped = false
        var depthWarned = false
        var filesWarned = false
        var fileSizeWarned = false

        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isDirectoryKey,
            .fileSizeKey,
            .isSymbolicLinkKey,
            .contentModificationDateKey,
        ]
        let resourceKeys = Array(keys)

        var queue: [(url: URL, depth: Int)] = [(root, 0)]
        var queueHead = 0

        while queueHead < queue.count, stopped == false {
            let (directory, depth) = queue[queueHead]
            queueHead += 1
            let contents: [URL]
            do {
                contents = try fileManager.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: resourceKeys,
                    options: []
                )
            } catch {
                if depth == 0 {
                    throw DirectoryWalkError.listingFailed(directory.path)
                }
                warnings.append(
                    ScanWarning(
                        code: "io.list",
                        message: "Failed to list \(directory.path)"
                    )
                )
                continue
            }

            for item in contents.sorted(by: { $0.path < $1.path }) {
                if stopped { break }

                let childDepth = depth + 1
                if childDepth > bounds.maxDepth {
                    if depthWarned == false {
                        warnings.append(
                            ScanWarning(
                                code: "cap.depth",
                                message: "Stopped descending past depth \(bounds.maxDepth)"
                            )
                        )
                        depthWarned = true
                    }
                    continue
                }

                let values: URLResourceValues
                do {
                    values = try item.resourceValues(forKeys: keys)
                } catch {
                    warnings.append(
                        ScanWarning(
                            code: "io.stat",
                            message: "Failed to read metadata for \(item.path)"
                        )
                    )
                    continue
                }

                if values.isSymbolicLink == true {
                    continue
                }

                if values.isDirectory == true {
                    queue.append((item.standardizedFileURL, childDepth))
                    continue
                }

                if values.isRegularFile != true {
                    if values.isSymbolicLink == nil,
                       values.isDirectory == nil,
                       values.isRegularFile == nil {
                        warnings.append(
                            ScanWarning(
                                code: "io.stat",
                                message: "Failed to read metadata for \(item.path)"
                            )
                        )
                    }
                    continue
                }

                if filesVisited >= bounds.maxFiles {
                    if filesWarned == false {
                        warnings.append(
                            ScanWarning(
                                code: "cap.files",
                                message: "Stopped after \(bounds.maxFiles) files"
                            )
                        )
                        filesWarned = true
                    }
                    stopped = true
                    break
                }

                let size = Int64(values.fileSize ?? 0)
                if size > bounds.maxFileBytes {
                    if fileSizeWarned == false {
                        warnings.append(
                            ScanWarning(
                                code: "cap.file-size",
                                message: "Skipped file over \(bounds.maxFileBytes) bytes"
                            )
                        )
                        fileSizeWarned = true
                    }
                    skippedOversize += 1
                    filesVisited += 1
                    continue
                }

                let file = WalkedFile(
                    url: item.standardizedFileURL,
                    size: size,
                    modified: values.contentModificationDate
                )
                filesVisited += 1
                switch use(file.url, file.modified) {
                case .read: files.append(file)
                case .stale: stale.append(file)
                case .ignored: break
                }
            }
        }

        let kept = newestWithinByteCap(files)
        if kept.count < files.count {
            warnings.append(
                ScanWarning(
                    code: "cap.bytes",
                    message: "Stopped after \(bounds.maxTotalBytes) total bytes"
                )
            )
            filesVisited -= files.count - kept.count
        }

        return DirectoryWalkResult(
            fileURLs: kept.map(\.url),
            warnings: warnings,
            filesVisited: filesVisited,
            bytesAccounted: kept.reduce(0) { $0 + $1.size },
            skippedOversize: skippedOversize,
            staleURLs: newestFirst(stale).map { stale[$0].url }
        )
    }

    /// The newest files that fit the byte cap, still in walk order.
    private func newestWithinByteCap(_ files: [WalkedFile]) -> [WalkedFile] {
        guard files.reduce(0, { $0 + $1.size }) > bounds.maxTotalBytes else { return files }
        var kept: [Int] = []
        var bytes: Int64 = 0
        for index in newestFirst(files) {
            bytes += files[index].size
            guard bytes <= bounds.maxTotalBytes else { break }
            kept.append(index)
        }
        return kept.sorted().map { files[$0] }
    }

    /// Indices by modification time, then walk order. No time counts as newest.
    private func newestFirst(_ files: [WalkedFile]) -> [Int] {
        files.indices.sorted { lhs, rhs in
            let left = files[lhs].modified ?? .distantFuture
            let right = files[rhs].modified ?? .distantFuture
            return left == right ? lhs < rhs : left > right
        }
    }
}

private struct WalkedFile {
    var url: URL
    var size: Int64
    var modified: Date?
}
