import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import RVDomain
import RVEngine

/// Path / cwd / repo I/O for the filesystem analyzer. Classification stays pure.
enum FilesystemLiveProbe {
    static let symlinkHopLimit = 8

    /// Probe the command the door unwrapped: the inner command and its peeled
    /// cwd when unwrap completed, the original command otherwise.
    static func context(
        unwrapped: UnwrapOutcome,
        command: ShellCommand,
        cwd: WorkingDirectory?,
        homeDirectory: HomePath?
    ) -> FilesystemAnalysisWorld {
        switch unwrapped {
        case .complete(let extracted):
            return context(
                command: extracted.command,
                cwd: extracted.workingDirectory.map { placingHome($0, home: homeDirectory) } ?? cwd,
                homeDirectory: homeDirectory
            )
        case .limited:
            return context(command: command, cwd: cwd, homeDirectory: homeDirectory)
        }
    }

    static func context(
        command: ShellCommand,
        cwd: WorkingDirectory?,
        homeDirectory: HomePath?
    ) -> FilesystemAnalysisWorld {
        let paths = filesystemApparentPaths(command)
        guard let working = cwd?.rawValue else {
            return .probed(
                FilesystemAnalysisContext(
                    workingDirectory: cwd,
                    homeDirectory: homeDirectory,
                    facts: paths.map { apparent in
                        resolve(
                            apparent: apparent,
                            workingDirectory: nil,
                            homeDirectory: homeDirectory
                        )
                    }
                )
            )
        }
        guard let resolvedCwd = resolveExistingDirectory(working) else {
            return .probed(
                FilesystemAnalysisContext(
                    workingDirectory: cwd,
                    homeDirectory: homeDirectory,
                    facts: paths.map { apparent in
                        FilesystemPathFact(
                            apparent: apparent,
                            canonical: lexicalFilesystemPath(
                                apparent,
                                workingDirectory: cwd,
                                homeDirectory: homeDirectory
                            ),
                            resolution: .uncertain
                        )
                    }
                )
            )
        }
        let facts = paths.map { apparent in
            resolve(
                apparent: apparent,
                workingDirectory: resolvedCwd,
                homeDirectory: homeDirectory
            )
        }
        return .probed(
            FilesystemAnalysisContext(
                workingDirectory: WorkingDirectory(validating: resolvedCwd) ?? cwd,
                repositoryRoot: discoverRepositoryRoot(from: resolvedCwd),
                homeDirectory: homeDirectory,
                catalog: .dayOne,
                facts: facts,
                wiringLinks: wiringLinks(
                    namedBy: command, workingDirectory: WorkingDirectory(validating: resolvedCwd), homeDirectory: homeDirectory)
            )
        )
    }

    static func discoverRepositoryRoot(from cwd: String) -> RepositoryRoot? {
        guard let start = resolveExistingDirectory(cwd) else { return nil }
        var path = start
        var seen = Set<String>()
        while seen.insert(path).inserted {
            let git = path == "/" ? "/.git" : path + "/.git"
            if FileManager.default.fileExists(atPath: git) {
                return RepositoryRoot(validating: path)
            }
            if path == "/" { break }
            path = lexicalParent(path)
        }
        return nil
    }

    static func resolve(
        apparent: String,
        workingDirectory: String?,
        homeDirectory: HomePath?
    ) -> FilesystemPathFact {
        let started = lexicalFilesystemPath(
            apparent,
            workingDirectory: workingDirectory.flatMap(WorkingDirectory.init(validating:)),
            homeDirectory: homeDirectory
        )
        let fact = follow(
            path: started,
            apparent: apparent,
            hops: 0,
            visited: [],
            followedSymlink: false
        )
        // A hard link to a wiring file is that file: classify the inode's
        // wiring spelling, not the innocent-looking name.
        if let home = homeDirectory?.rawValue,
           let wiring = RVWiringPaths.wiringFileSharingInode(fact.canonical, home: home) {
            return FilesystemPathFact(apparent: apparent, canonical: wiring, followedSymlink: true, resolution: .resolved)
        }
        return fact
    }

    /// What `WiringWrites` needs to judge `command`, and no more.
    static func wiringContext(
        for command: ShellCommand, cwd: WorkingDirectory?, homeDirectory: HomePath?
    ) -> FilesystemAnalysisContext {
        let folder = cwd.flatMap { resolveExistingDirectory($0.rawValue) }.flatMap(WorkingDirectory.init(validating:)) ?? cwd
        return FilesystemAnalysisContext(
            workingDirectory: folder,
            repositoryRoot: folder.flatMap { discoverRepositoryRoot(from: $0.rawValue) },
            homeDirectory: homeDirectory,
            wiringLinks: wiringLinks(namedBy: command, workingDirectory: folder, homeDirectory: homeDirectory))
    }

    /// The links `command` may reach rv's wiring through.
    static func wiringLinks(
        namedBy command: ShellCommand, workingDirectory: WorkingDirectory?, homeDirectory: HomePath?
    ) -> [WiringLink] {
        guard let homeDirectory else { return [] }
        let search = WiringLinkSearch(
            home: homeDirectory.rawValue,
            look: { path in
                switch lstatKind(path) {
                case .missing: .nothing
                case .symlink:
                    .link(to: follow(path: path, apparent: path, hops: 0, visited: [], followedSymlink: false).canonical)
                case .other, .error: .other
                }
            },
            list: { folder in
                do {
                    return try FileManager.default.contentsOfDirectory(atPath: folder)
                } catch {
                    // A folder rv can't list names no link: the glob takes
                    // in nothing for the shell either.
                    return []
                }
            })
        return search.links(
            namedBy: command,
            in: FilesystemAnalysisContext(workingDirectory: workingDirectory, homeDirectory: homeDirectory))
    }
}

private enum LstatKind {
    case missing
    case symlink
    case other
    case error
}

private func follow(
    path: String,
    apparent: String,
    hops: Int,
    visited: Set<String>,
    followedSymlink: Bool
) -> FilesystemPathFact {
    if hops > FilesystemLiveProbe.symlinkHopLimit {
        return FilesystemPathFact(
            apparent: apparent,
            canonical: path,
            followedSymlink: followedSymlink,
            resolution: .uncertain
        )
    }

    let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
    var resolved = path.hasPrefix("/") ? "/" : ""
    var hopsUsed = hops
    var visitedPaths = visited
    var followed = followedSymlink
    var index = 0
    while index < parts.count {
        let part = parts[index]
        let candidate: String
        if resolved.isEmpty {
            candidate = part
        } else if resolved == "/" {
            candidate = "/" + part
        } else {
            candidate = resolved + "/" + part
        }

        switch lstatKind(candidate) {
        case .missing:
            let remainder = parts[index...].joined(separator: "/")
            let lexical = resolved.isEmpty
                ? remainder
                : (resolved == "/" ? "/" + remainder : resolved + "/" + remainder)
            return FilesystemPathFact(
                apparent: apparent,
                canonical: collapseMissing(lexical),
                followedSymlink: followed,
                resolution: .lexical
            )
        case .error:
            return FilesystemPathFact(
                apparent: apparent,
                canonical: candidate,
                followedSymlink: followed,
                resolution: .uncertain
            )
        case .other:
            resolved = candidate
            index += 1
        case .symlink:
            // System root symlinks (/var -> private/var, /tmp -> private/tmp) are
            // not user-controlled loops. Revisiting them via different absolute
            // paths (e.g. outer /var/folders/.../ssh-link -> dest /var/folders/...)
            // must not be treated as a loop. Skip visited check for them.
            let isSystemRoot = candidate == "/var" || candidate == "/tmp"
            if !isSystemRoot, visitedPaths.contains(candidate) {
                return FilesystemPathFact(
                    apparent: apparent,
                    canonical: candidate,
                    followedSymlink: true,
                    resolution: .uncertain
                )
            }
            hopsUsed += 1
            if hopsUsed > FilesystemLiveProbe.symlinkHopLimit {
                return FilesystemPathFact(
                    apparent: apparent,
                    canonical: candidate,
                    followedSymlink: true,
                    resolution: .uncertain
                )
            }
            if !isSystemRoot {
                visitedPaths.insert(candidate)
            }
            guard let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate)
            else {
                return FilesystemPathFact(
                    apparent: apparent,
                    canonical: candidate,
                    followedSymlink: true,
                    resolution: .uncertain
                )
            }
            followed = true
            let destAbsolute: String
            if dest.hasPrefix("/") {
                destAbsolute = dest
            } else {
                destAbsolute = joinLive(lexicalParent(candidate), dest)
            }
            let destFact = follow(
                path: destAbsolute,
                apparent: apparent,
                hops: hopsUsed,
                visited: visitedPaths,
                followedSymlink: true
            )
            switch destFact.resolution {
            case .uncertain:
                return destFact
            case .resolved, .lexical:
                resolved = destFact.canonical
                index += 1
            }
        }
    }
    let finished = resolved.isEmpty ? (path.hasPrefix("/") ? "/" : "") : resolved
    if let canonical = canonicalExistingPath(finished) {
        return FilesystemPathFact(
            apparent: apparent,
            canonical: canonical,
            followedSymlink: followed,
            resolution: followed ? .resolved : .lexical
        )
    }
    return FilesystemPathFact(
        apparent: apparent,
        canonical: finished,
        followedSymlink: followed,
        resolution: followed ? .resolved : .lexical
    )
}

private func lstatKind(_ path: String) -> LstatKind {
    var info = stat()
    // unsafe: lstat gets String arguments as C strings that live for the call; `&` passes pointers to locals
    // (`info`) that outlive the call.
    if unsafe lstat(path, &info) != 0 {
        return errno == ENOENT ? .missing : .error
    }
    if (info.st_mode & S_IFMT) == S_IFLNK {
        return .symlink
    }
    return .other
}

private func lexicalParent(_ path: String) -> String {
    if path == "/" { return "/" }
    var trimmed = path
    if trimmed.count > 1, trimmed.hasSuffix("/") {
        trimmed.removeLast()
    }
    guard let slash = trimmed.lastIndex(of: "/") else { return "." }
    if slash == trimmed.startIndex { return "/" }
    return String(trimmed[..<slash])
}

private func joinLive(_ left: String, _ right: String) -> String {
    if right.hasPrefix("/") { return right }
    if left == "/" { return "/" + right }
    if left.hasSuffix("/") { return left + right }
    return left + "/" + right
}

private func collapseMissing(_ path: String) -> String {
    lexicalFilesystemPath(path, workingDirectory: nil, homeDirectory: nil)
}

func resolveExistingDirectory(_ path: String) -> String? {
    var isDirectory: ObjCBool = false
    // unsafe: `&` passes pointers to locals (`isDirectory`) that outlive the call.
    guard unsafe FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
        isDirectory.boolValue
    else {
        return nil
    }
    return canonicalExistingPath(path)
}

func canonicalExistingPath(_ path: String) -> String? {
    guard FileManager.default.fileExists(atPath: path) else { return nil }
    let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    return resolved.isEmpty ? nil : resolved
}
