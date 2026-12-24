#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolationCore

/// Bounds on one `rv workspace upload` or `download`.
public struct WorkspaceTransferLimits: Sendable, Equatable {
    /// Files and directories, the transferred top included.
    public var maxEntries: Int
    /// Bytes of file content, planned and actually copied.
    public var maxBytes: UInt64
    /// Components below the transferred top.
    public var maxDepth: Int
    /// Directory entries read, ignored ones included.
    public var maxNames: Int
    /// `.gitignore` rules held at once (the rules of one directory chain).
    public var maxIgnoreRules: Int
    /// Pattern bytes of those rules.
    public var maxIgnoreBytes: Int
    /// Rule-against-name match attempts in one plan (each held rule tried
    /// on each name read), so hostile rules and names cannot burn CPU.
    public var maxIgnoreEvaluations: Int

    public init(
        maxEntries: Int, maxBytes: UInt64, maxDepth: Int,
        maxNames: Int = 200_000, maxIgnoreRules: Int = 10_000, maxIgnoreBytes: Int = 1 << 20,
        maxIgnoreEvaluations: Int = 20_000_000
    ) {
        self.maxEntries = maxEntries
        self.maxBytes = maxBytes
        self.maxDepth = maxDepth
        self.maxNames = maxNames
        self.maxIgnoreRules = maxIgnoreRules
        self.maxIgnoreBytes = maxIgnoreBytes
        self.maxIgnoreEvaluations = maxIgnoreEvaluations
    }

    public static let standard = WorkspaceTransferLimits(maxEntries: 20_000, maxBytes: 2 << 30, maxDepth: 64)
}

public struct WorkspaceTransferSummary: Sendable, Equatable {
    public let files: Int
    public let directories: Int
    public let bytes: UInt64
    /// Entries `.gitignore` (or the `.git` rule) left out.
    public let ignored: Int

    public init(files: Int, directories: Int, bytes: UInt64, ignored: Int) {
        self.files = files
        self.directories = directories
        self.bytes = bytes
        self.ignored = ignored
    }
}

/// Why a transfer did not happen, or stopped. Paths are the caller's
/// spelling (host paths) or workspace/tree-relative, with control
/// characters escaped (`\x0a`).
public enum WorkspaceTransferRefusal: Error, Sendable, Equatable, CustomStringConvertible {
    /// `..`, a relative host path, an absolute workspace path, empty, or control characters.
    case unsafePath(String)
    case missing(String)
    /// Transfers never read, write or copy through a symlink.
    case symlink(String)
    /// A FIFO, socket or device.
    case specialFile(String)
    /// A name that is not UTF-8, too long, or holds control characters.
    case unsafeName(String)
    /// Another file system inside the tree.
    case otherDevice(String)
    /// An upload source file with another name elsewhere on the host.
    case hardLinked(String)
    /// An upload source inside or containing rv's config dir or the workspace.
    case protectedSource(String)
    /// A workspace control or run-later path, or a host path under rv's
    /// config or install dirs or inside the workspace.
    case protectedDestination(String)
    case destinationExists(String)
    /// A transfer path through a `.git` directory (any case): git runs its
    /// config and hooks wherever it lands.
    case gitDirectory(String)
    /// A download would create files host tools run or trust (`.envrc`,
    /// `.claude/settings.json`, ...) at the top of the new directory. The
    /// cage protects those names only at the workspace root.
    case protectedEntries([String])
    /// An upload would put a file where a directory is, or the reverse.
    case destinationConflict(String)
    case tooManyEntries(Int)
    case tooLarge(UInt64)
    case tooDeep(Int)
    /// More directory entries than `maxNames`, ignored ones included.
    case tooManyNames(Int)
    /// More `.gitignore` rules (or bytes of them) than the caps, or one
    /// `.gitignore` over 256 KiB.
    case tooManyIgnoreRules(Int)
    /// More rule-against-name match attempts than `maxIgnoreEvaluations`.
    case tooMuchIgnoreMatching(Int)
    case nothingSelected
    /// The tree changed between planning and copying.
    case changed(String)
    case io(String, Int32)

    public var description: String {
        switch self {
        case .unsafePath(let path): "\(path): unsafe path (no '..', host paths absolute, workspace paths relative)"
        case .missing(let path): "\(path): no such file or directory"
        case .symlink(let path): "\(path) is a symlink; transfers do not follow or copy symlinks"
        case .specialFile(let path): "\(path) is not a regular file or directory"
        case .unsafeName(let path): "\(path): unsafe file name"
        case .otherDevice(let path): "\(path) is on another file system"
        case .hardLinked(let path): "\(path) has other hard links; uploads refuse aliased files"
        case .protectedSource(let path): "\(path) is, holds, or is inside rv's config dir or the workspace"
        case .protectedDestination(let path): "\(path) is a protected path"
        case .destinationExists(let path): "\(path) already exists; choose a new destination"
        case .gitDirectory(let path): "\(path) is or is inside a .git directory; transfers never copy one"
        case .protectedEntries(let paths):
            "would create files host tools run or trust: \(paths.joined(separator: ", ")); copy them by hand after reading them"
        case .destinationConflict(let path): "\(path) exists with a different type"
        case .tooManyEntries(let limit): "more than \(limit) files and directories"
        case .tooLarge(let limit): "more than \(limit) bytes"
        case .tooDeep(let limit): "nested more than \(limit) directories deep"
        case .tooManyNames(let limit): "more than \(limit) directory entries, ignored ones included"
        case .tooManyIgnoreRules(let limit): "more than \(limit) .gitignore rules, or an oversized .gitignore"
        case .tooMuchIgnoreMatching(let limit): "more than \(limit) .gitignore match attempts; use --no-gitignore or a smaller tree"
        case .nothingSelected: "nothing to copy (everything is ignored)"
        case .changed(let path): "\(path) changed during the transfer; nothing more was copied"
        case .io(let path, let code): "\(path): \(String(cString: strerror(code)))"
        }
    }
}

/// Copy host files into the live workspace (`source` is owner-named).
public struct WorkspaceUploadRequest: Sendable {
    public let source: String
    public let workspace: String
    /// Workspace-relative. Nil is the source's name at the workspace root;
    /// `.` merges a directory into the workspace root.
    public let destination: String?
    /// Host directories no upload may read from (rv's config dir).
    public let protectedRoots: [String]
    public let gitignore: Bool
    public let limits: WorkspaceTransferLimits
    /// The resolved parent directory the owner approved; a transfer whose
    /// parent now resolves elsewhere is refused (`changed`).
    public var approvedParent: String?
    /// Tests only: runs between planning and the re-check before copying.
    var afterPlan: (@Sendable () -> Void)?

    public init(
        source: String, workspace: String, destination: String?, protectedRoots: [String],
        gitignore: Bool, limits: WorkspaceTransferLimits = .standard
    ) {
        self.source = source
        self.workspace = workspace
        self.destination = destination
        self.protectedRoots = protectedRoots
        self.gitignore = gitignore
        self.limits = limits
    }
}

/// Copy workspace files to a new host path the owner names.
public struct WorkspaceDownloadRequest: Sendable {
    public let workspace: String
    /// Workspace-relative; `.` is the whole workspace.
    public let source: String
    /// Absolute host path that must not exist yet.
    public let destination: String
    /// Host directories no download may write into (rv's config and
    /// install dirs). The workspace is always protected too.
    public let protectedRoots: [String]
    public let gitignore: Bool
    public let limits: WorkspaceTransferLimits
    /// The resolved parent directory the owner approved; a transfer whose
    /// parent now resolves elsewhere is refused (`changed`).
    public var approvedParent: String?
    /// Tests only: runs between planning and the re-check before copying.
    var afterPlan: (@Sendable () -> Void)?

    public init(
        workspace: String, source: String, destination: String, protectedRoots: [String],
        gitignore: Bool, limits: WorkspaceTransferLimits = .standard
    ) {
        self.workspace = workspace
        self.source = source
        self.destination = destination
        self.protectedRoots = protectedRoots
        self.gitignore = gitignore
        self.limits = limits
    }
}

/// File transfer between the host and a live workspace.
///
/// Every guest (Seatbelt, the Linux micro-VM and the macOS VM) works on
/// the workspace volume mounted at the project path, so the host side of a
/// transfer is a copy between that volume and a host path: no guest
/// channel, and the guest never names a host path. Each tree is planned
/// first (names, types, caps, protected paths) and then copied by
/// descriptor, one `openat(O_NOFOLLOW)` per component, so a symlink or a
/// swapped directory cannot redirect a read or write. A download writes
/// only below a destination it creates, and removes it on failure.
public enum WorkspaceTransfer {
    public static func upload(_ request: WorkspaceUploadRequest) -> Result<WorkspaceTransferSummary, WorkspaceTransferRefusal> {
        do throws(WorkspaceTransferRefusal) {
            return copyUpload(try prepareUpload(request), limits: request.limits)
        } catch {
            return .failure(error)
        }
    }

    public static func download(_ request: WorkspaceDownloadRequest) -> Result<WorkspaceTransferSummary, WorkspaceTransferRefusal> {
        do throws(WorkspaceTransferRefusal) {
            return copyDownload(try prepareDownload(request), limits: request.limits)
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Paths (pure)

    /// Workspace-relative components: `.` and empty segments dropped, `..`,
    /// a leading `/`, control characters and unsafe names refused.
    static func workspaceComponents(_ path: String) -> Result<[String], WorkspaceTransferRefusal> {
        guard path.isEmpty == false, path.hasPrefix("/") == false, hasControlCharacter(path) == false else {
            return .failure(.unsafePath(escaped(path)))
        }
        var components: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) where part != "." {
            guard part != "..", isSafeName(Array(part.utf8)) else { return .failure(.unsafePath(escaped(path))) }
            components.append(String(part))
        }
        return .success(components)
    }

    /// An absolute host path split into its parent and final name.
    static func hostParentAndName(_ path: String) -> Result<(parent: String, name: String), WorkspaceTransferRefusal> {
        guard path.hasPrefix("/"), hasControlCharacter(path) == false else { return .failure(.unsafePath(escaped(path))) }
        var components: [String] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) where part != "." {
            guard part != "..", isSafeName(Array(part.utf8)) else { return .failure(.unsafePath(escaped(path))) }
            components.append(String(part))
        }
        guard let name = components.last else { return .failure(.unsafePath(escaped(path))) }
        return .success(("/" + components.dropLast().joined(separator: "/"), name))
    }

    /// Workspace paths an upload never writes: rv and git control paths
    /// (all of `.git`, stricter than the cage) and the run-later files and
    /// trees host tools execute or trust. Compared case-folded, as on a
    /// case-insensitive volume.
    static func isProtectedWorkspacePath(_ components: [String]) -> Bool {
        guard components.isEmpty == false else { return false }
        let path = components.map(ProtectedWorkspacePaths.folded).joined(separator: "/")
        return protectedWorkspacePrefixes.contains { protected in
            path == protected || path.hasPrefix(protected + "/")
        }
    }

    private static let protectedWorkspacePrefixes: [String] =
        ([ProtectedWorkspacePaths.gitDirectory] + ProtectedWorkspacePaths.paths).map(ProtectedWorkspacePaths.folded)

    /// `.git` in any case: the walk skips it below the top, and a transfer
    /// path through one is refused.
    static func isGitDirectoryName(_ name: String) -> Bool {
        name.lowercased() == ".git"
    }

    static func isSafeName(_ bytes: [UInt8]) -> Bool {
        guard bytes.isEmpty == false, bytes.count <= 255, bytes != [0x2E], bytes != [0x2E, 0x2E] else { return false }
        guard bytes.allSatisfy({ $0 >= 0x20 && $0 != 0x7F && $0 != 0x2F }) else { return false }
        return String(validating: bytes, as: UTF8.self) != nil
    }

    private static func hasControlCharacter(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }

    /// Display form: control characters as `\xNN`, invalid UTF-8 replaced.
    public static func escaped(_ text: String) -> String {
        escaped(Array(text.utf8))
    }

    static func escaped(_ bytes: [UInt8]) -> String {
        var out = ""
        for scalar in String(decoding: bytes, as: UTF8.self).unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                out += "\\x" + String(scalar.value, radix: 16).leftPadded(to: 2)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}

private extension String {
    func leftPadded(to width: Int) -> String {
        count >= width ? self : String(repeating: "0", count: width - count) + self
    }
}

// MARK: - File system plumbing

struct NodeIdentity: Hashable {
    let device: UInt64
    let inode: UInt64

    init(_ info: stat) {
        device = UInt64(truncatingIfNeeded: info.st_dev)
        inode = UInt64(truncatingIfNeeded: info.st_ino)
    }
}

enum NodeKind {
    case directory, file, symlink, special

    init(_ info: stat) {
        switch info.st_mode & S_IFMT {
        case S_IFDIR: self = .directory
        case S_IFREG: self = .file
        case S_IFLNK: self = .symlink
        default: self = .special
        }
    }
}

func lstatAt(_ directory: Int32, _ name: String) -> (stat?, Int32) {
    var info = stat()
    let result = name.withCString { fstatat(directory, $0, &info, AT_SYMLINK_NOFOLLOW) }
    return result == 0 ? (info, 0) : (nil, errno)
}

func fstatOf(_ fd: Int32) -> stat? {
    var info = stat()
    return fstat(fd, &info) == 0 ? info : nil
}

func openDirectoryAt(_ parent: Int32, _ name: String) -> OwnedDescriptor? {
    OwnedDescriptor(name.withCString { openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) })
}

/// Entry names of an open directory as raw bytes, `.`/`..` dropped.
enum DirectoryListing {
    case names([[UInt8]])
    /// More than the limit: reading stopped there.
    case tooMany
    case failed(Int32)
}

/// Entry names of an open directory as raw bytes, `.`/`..` dropped, at
/// most `limit` of them.
func directoryNames(_ fd: Int32, limit: Int = .max) -> DirectoryListing {
    guard let copy = OwnedDescriptor(duplicating: fd), let stream = fdopendir(copy.raw) else { return .failed(errno) }
    // `closedir` closes it.
    _ = copy.release()
    defer { closedir(stream) }
    var names: [[UInt8]] = []
    while true {
        errno = 0
        guard let entry = readdir(stream) else { return errno == 0 ? .names(names) : .failed(errno) }
        let bytes = withUnsafeBytes(of: &entry.pointee.d_name) { raw in Array(raw.prefix(while: { $0 != 0 })) }
        if bytes == [0x2E] || bytes == [0x2E, 0x2E] { continue }
        guard names.count < limit else { return .tooMany }
        names.append(bytes)
    }
}

/// `realpath` of the longest existing prefix plus the rest, so a protected
/// root that does not exist yet still compares by its eventual path.
private func resolvedPath(_ path: String) -> String {
    var head = path
    var tail: [String] = []
    while true {
        if let real = realpath(head, nil) {
            defer { free(real) }
            let base = String(cString: real)
            return tail.isEmpty ? base : (base == "/" ? "" : base) + "/" + tail.reversed().joined(separator: "/")
        }
        let url = URL(fileURLWithPath: head)
        let parent = url.deletingLastPathComponent().path
        guard parent != head, parent.isEmpty == false else { return path }
        tail.append(url.lastPathComponent)
        head = parent
    }
}

/// Identities of `/` and every directory on the way to the resolved
/// path, and of the path itself when it exists (not followed).
private func identityChain(_ resolved: String) -> Set<NodeIdentity> {
    var chain = Set<NodeIdentity>()
    var prefix = ""
    var info = stat()
    if lstat("/", &info) == 0 { chain.insert(NodeIdentity(info)) }
    for part in resolved.split(separator: "/") {
        prefix += "/" + part
        guard lstat(prefix, &info) == 0 else { break }
        chain.insert(NodeIdentity(info))
    }
    return chain
}

/// Lexical (case-folded) and inode comparison of two resolved paths.
private struct ResolvedNode {
    let path: String
    let folded: String
    let identity: NodeIdentity?
    let chain: Set<NodeIdentity>

    init(_ path: String) {
        let resolved = resolvedPath(path)
        self.path = resolved
        folded = resolved.lowercased()
        var info = stat()
        identity = lstat(resolved, &info) == 0 ? NodeIdentity(info) : nil
        chain = identityChain(resolved)
    }

    /// Whether `resolved` (an absolute resolved path) is this node or below it.
    func lexicallyContains(_ resolved: String) -> Bool {
        let candidate = resolved.lowercased()
        return candidate == folded || candidate.hasPrefix(folded == "/" ? "/" : folded + "/")
    }
}

// MARK: - Planning

struct PlannedEntry {
    /// Components below the transferred top; empty for the top itself.
    let path: [String]
    let isDirectory: Bool
    let identity: NodeIdentity
    let size: UInt64
    let executable: Bool
}

struct TransferPlan {
    var entries: [PlannedEntry] = []
    var ignored = 0
    var bytes: UInt64 = 0

    var summary: WorkspaceTransferSummary {
        WorkspaceTransferSummary(
            files: entries.filter { $0.isDirectory == false }.count,
            directories: entries.filter(\.isDirectory).count,
            bytes: bytes, ignored: ignored
        )
    }
}

private struct TreePlanner {
    let limits: WorkspaceTransferLimits
    let gitignore: Bool
    /// Prepended to tree paths in refusals.
    let label: [String]
    let device: UInt64
    let refuseHardLinks: Bool
    /// Directories no upload may read (rv's config dir, the workspace).
    var forbidden: Set<NodeIdentity> = []
    var plan = TransferPlan()
    /// Rules of the directories on the current path only (pushed on entry,
    /// truncated on exit).
    private var rules = GitignoreRules()
    private var namesRead = 0
    private var ignoreEvaluations = 0

    private static let maxGitignoreBytes = 256 * 1024

    func display(_ path: [String]) -> String {
        WorkspaceTransfer.escaped((label + path).joined(separator: "/"))
    }

    /// Plans the top `name` inside `parent`, then everything below it.
    mutating func planTop(parent: Int32, name: String) -> WorkspaceTransferRefusal? {
        let (found, code) = lstatAt(parent, name)
        guard let info = found else {
            return code == ENOENT ? .missing(display([])) : .io(display([]), code)
        }
        if let refusal = admit(info, path: []) { return refusal }
        guard NodeKind(info) == .directory else { return checkSelection() }
        guard let directory = openDirectoryAt(parent, name) else { return .io(display([]), errno) }
        guard let opened = fstatOf(directory.raw), NodeIdentity(opened) == NodeIdentity(info) else { return .changed(display([])) }
        if let refusal = planDirectory(directory.raw, path: []) { return refusal }
        return checkSelection()
    }

    private func checkSelection() -> WorkspaceTransferRefusal? {
        plan.entries.contains { $0.isDirectory == false } ? nil : .nothingSelected
    }

    /// Kind, device, alias and cap checks for one selected entry.
    private mutating func admit(_ info: stat, path: [String]) -> WorkspaceTransferRefusal? {
        if path.count > limits.maxDepth { return .tooDeep(limits.maxDepth) }
        let kind = NodeKind(info)
        switch kind {
        case .symlink: return .symlink(display(path))
        case .special: return .specialFile(display(path))
        case .directory, .file: break
        }
        if UInt64(truncatingIfNeeded: info.st_dev) != device { return .otherDevice(display(path)) }
        let size = kind == .file ? UInt64(max(0, Int64(info.st_size))) : 0
        if kind == .file, refuseHardLinks, info.st_nlink > 1 { return .hardLinked(display(path)) }
        if kind == .directory, forbidden.contains(NodeIdentity(info)) { return .protectedSource(display(path)) }
        plan.entries.append(PlannedEntry(
            path: path, isDirectory: kind == .directory, identity: NodeIdentity(info),
            size: size, executable: info.st_mode & 0o100 != 0
        ))
        plan.bytes += size
        if plan.entries.count > limits.maxEntries { return .tooManyEntries(limits.maxEntries) }
        if plan.bytes > limits.maxBytes { return .tooLarge(limits.maxBytes) }
        return nil
    }

    private mutating func planDirectory(_ fd: Int32, path: [String]) -> WorkspaceTransferRefusal? {
        let raw: [[UInt8]]
        switch directoryNames(fd, limit: limits.maxNames - namesRead) {
        case .tooMany: return .tooManyNames(limits.maxNames)
        case .failed(let code): return .io(display(path), code)
        case .names(let listed): raw = listed
        }
        namesRead += raw.count
        var names: [String] = []
        for bytes in raw {
            guard WorkspaceTransfer.isSafeName(bytes), let name = String(validating: bytes, as: UTF8.self) else {
                return .unsafeName(display(path) + (path.isEmpty && label.isEmpty ? "" : "/") + WorkspaceTransfer.escaped(bytes))
            }
            names.append(name)
        }
        names.sort()
        let held = rules.count
        defer { rules.truncate(to: held) }
        if gitignore, names.contains(".gitignore") {
            let read = readGitignore(fd)
            if read.oversized { return .tooManyIgnoreRules(limits.maxIgnoreRules) }
            if let text = read.text { rules.append(text, base: path) }
            if rules.count > limits.maxIgnoreRules || rules.heldBytes > limits.maxIgnoreBytes {
                return .tooManyIgnoreRules(limits.maxIgnoreRules)
            }
        }
        for name in names {
            let childPath = path + [name]
            // Always skipped, any case: a `.git` carries config git runs
            // (`core.fsmonitor`, hooks) wherever the tree lands.
            if WorkspaceTransfer.isGitDirectoryName(name) {
                plan.ignored += 1
                continue
            }
            let (found, code) = lstatAt(fd, name)
            guard let info = found else { return code == ENOENT ? .changed(display(childPath)) : .io(display(childPath), code) }
            if gitignore {
                ignoreEvaluations += rules.count
                if ignoreEvaluations > limits.maxIgnoreEvaluations { return .tooMuchIgnoreMatching(limits.maxIgnoreEvaluations) }
            }
            if gitignore, rules.isIgnored(childPath, isDirectory: NodeKind(info) == .directory) {
                plan.ignored += 1
                continue
            }
            if let refusal = admit(info, path: childPath) { return refusal }
            guard NodeKind(info) == .directory else { continue }
            guard let child = openDirectoryAt(fd, name) else { return .io(display(childPath), errno) }
            guard let opened = fstatOf(child.raw), NodeIdentity(opened) == NodeIdentity(info) else {
                return .changed(display(childPath))
            }
            if let refusal = planDirectory(child.raw, path: childPath) { return refusal }
        }
        return nil
    }

    /// A regular `.gitignore` of bounded size; a non-regular one contributes
    /// no rules (the walk refuses it as an entry anyway), an oversized one
    /// refuses the transfer.
    private func readGitignore(_ directory: Int32) -> (text: String?, oversized: Bool) {
        guard let file = OwnedDescriptor(
            ".gitignore".withCString { openat(directory, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) })
        else { return (nil, false) }
        guard let info = fstatOf(file.raw), NodeKind(info) == .file else { return (nil, false) }
        guard info.st_size <= Self.maxGitignoreBytes else { return (nil, true) }
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while bytes.count <= Self.maxGitignoreBytes {
            let count = buffer.withUnsafeMutableBytes { read(file.raw, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            bytes += buffer.prefix(count)
        }
        guard bytes.count <= Self.maxGitignoreBytes else { return (nil, true) }
        return (String(decoding: bytes, as: UTF8.self), false)
    }
}

// MARK: - Prepared transfers

struct PreparedTransfer: ~Copyable {
    let sourceParent: OwnedDescriptor
    let sourceName: String
    let destinationParent: OwnedDescriptor
    /// Nil: the top is merged into `destinationParent` itself (upload to `.`).
    let destinationName: String?
    let destinationDevice: UInt64
    /// Displayed in refusals about destination entries.
    let destinationLabel: [String]
    let plan: TransferPlan
}

/// An open directory and what `fstat` said about it then.
private struct PinnedDirectory: ~Copyable {
    let descriptor: OwnedDescriptor
    let info: stat

    init(_ descriptor: consuming OwnedDescriptor, display: String) throws(WorkspaceTransferRefusal) {
        guard let info = fstatOf(descriptor.raw) else { throw .io(display, errno) }
        self.descriptor = descriptor
        self.info = info
    }
}

/// Opens a resolved absolute directory one component at a time from `/`
/// with `O_NOFOLLOW`, so a component swapped for a symlink after
/// `realpath` refuses (`changed`) instead of being followed.
private func openDirectoryNoFollow(_ path: String, display: String) throws(WorkspaceTransferRefusal) -> PinnedDirectory {
    guard var current = OwnedDescriptor(open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)) else { throw .io(display, errno) }
    for part in path.split(separator: "/") {
        guard let next = openDirectoryAt(current.raw, String(part)) else {
            switch errno {
            case ENOENT: throw .missing(display)
            case ELOOP, ENOTDIR: throw .changed(display)
            case let code: throw .io(display, code)
            }
        }
        current = next
    }
    return try PinnedDirectory(current, display: display)
}

/// Identities of the open directory and every directory above it, found
/// through `..` from the descriptor itself (not a path), up to `/`. Nil
/// when a step cannot be read: the caller cannot rule out a protected
/// ancestor and refuses.
private func ancestorIdentities(_ fd: Int32) -> Set<NodeIdentity>? {
    var chain = Set<NodeIdentity>()
    guard var current = OwnedDescriptor(duplicating: fd) else { return nil }
    for _ in 0..<4096 {
        guard let info = fstatOf(current.raw) else { return nil }
        guard chain.insert(NodeIdentity(info)).inserted else { return chain }
        guard let parent = OwnedDescriptor(
            "..".withCString { openat(current.raw, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) })
        else { return nil }
        current = parent
    }
    return nil
}

private func openResolvedDirectory(_ path: String, display: String) throws(WorkspaceTransferRefusal) -> PinnedDirectory {
    guard let directory = OwnedDescriptor(open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)) else {
        throw errno == ENOENT ? .missing(display) : .io(display, errno)
    }
    return try PinnedDirectory(directory, display: display)
}

extension WorkspaceTransfer {
    private static func prepareUpload(_ request: WorkspaceUploadRequest) throws(WorkspaceTransferRefusal) -> PreparedTransfer {
        let source = try hostParentAndName(request.source).get()
        let destination = try workspaceComponents(request.destination ?? source.name).get()
        if isGitDirectoryName(source.name) { throw .gitDirectory(escaped(request.source)) }
        if destination.contains(where: isGitDirectoryName) {
            throw .gitDirectory(escaped(destination.joined(separator: "/")))
        }
        guard let realParent = realpathString(source.parent) else {
            throw errno == ENOENT ? .missing(escaped(request.source)) : .io(escaped(request.source), errno)
        }
        if let approved = request.approvedParent, approved != realParent { throw .changed(escaped(source.parent)) }
        let sourceDisplay = escaped(request.source)
        // Pinned once, by descriptor; every check below and the copy use it.
        let parent = try openDirectoryNoFollow(realParent, display: escaped(realParent))
        let (topInfo, code) = lstatAt(parent.descriptor.raw, source.name)
        guard let top = topInfo else { throw code == ENOENT ? .missing(sourceDisplay) : .io(sourceDisplay, code) }
        if NodeKind(top) == .symlink { throw .symlink(sourceDisplay) }
        guard var chain = ancestorIdentities(parent.descriptor.raw) else { throw .io(escaped(realParent), errno) }
        let topIdentity = NodeIdentity(top)
        chain.insert(topIdentity)
        let sourcePath = joined(realParent, source.name)
        let sourceNode = ResolvedNode(sourcePath)
        let workspaceNode = ResolvedNode(request.workspace)
        let roots = request.protectedRoots.map(ResolvedNode.init) + [workspaceNode]
        for root in roots {
            let inside = root.lexicallyContains(sourcePath) || (root.identity.map(chain.contains) ?? false)
            let holds = sourceNode.lexicallyContains(root.path) || root.chain.contains(topIdentity)
            if inside || holds { throw .protectedSource(sourceDisplay) }
        }
        if NodeKind(top) == .file, destination.isEmpty { throw .unsafePath(".") }
        var planner = TreePlanner(
            limits: request.limits, gitignore: request.gitignore, label: [source.name],
            device: UInt64(truncatingIfNeeded: top.st_dev), refuseHardLinks: true,
            forbidden: Set(roots.compactMap(\.identity))
        )
        if let refusal = planner.planTop(parent: parent.descriptor.raw, name: source.name) { throw refusal }
        for entry in planner.plan.entries where isProtectedWorkspacePath(destination + entry.path) {
            throw .protectedDestination(escaped((destination + entry.path).joined(separator: "/")))
        }
        request.afterPlan?()
        try requireStillAt(realParent, parent.info)

        let workspace = try openResolvedDirectory(workspaceNode.path, display: escaped(request.workspace))
        let device = UInt64(truncatingIfNeeded: workspace.info.st_dev)
        // Walk (and create) the directories above the destination now, so
        // a symlink or file on the way refuses before anything is copied.
        let destinationParent = try descend(
            workspace.descriptor.raw, through: destination.dropLast(), device: device, create: true)
        return PreparedTransfer(
            sourceParent: parent.descriptor, sourceName: source.name,
            destinationParent: destinationParent, destinationName: destination.last,
            destinationDevice: device, destinationLabel: Array(destination.dropLast()),
            plan: planner.plan
        )
    }

    private static func prepareDownload(_ request: WorkspaceDownloadRequest) throws(WorkspaceTransferRefusal) -> PreparedTransfer {
        let source = try workspaceComponents(request.source).get()
        if source.contains(where: isGitDirectoryName) { throw .gitDirectory(escaped(source.joined(separator: "/"))) }
        let destination = try hostParentAndName(request.destination).get()
        let destinationDisplay = escaped(request.destination)
        guard let realParent = realpathString(destination.parent) else {
            throw errno == ENOENT ? .missing(escaped(destination.parent)) : .io(escaped(destination.parent), errno)
        }
        if let approved = request.approvedParent, approved != realParent { throw .changed(escaped(destination.parent)) }
        // Pinned once, by descriptor; the protected-root check walks up from
        // this descriptor, and the copy writes only below it.
        let parent = try openDirectoryNoFollow(realParent, display: escaped(realParent))
        guard let chain = ancestorIdentities(parent.descriptor.raw) else { throw .io(escaped(realParent), errno) }
        let workspaceNode = ResolvedNode(request.workspace)
        let destinationPath = joined(realParent, destination.name)
        for root in request.protectedRoots.map(ResolvedNode.init) + [workspaceNode]
        where root.lexicallyContains(destinationPath) || (root.identity.map(chain.contains) ?? false) {
            throw .protectedDestination(destinationDisplay)
        }

        let workspace = try openResolvedDirectory(workspaceNode.path, display: escaped(request.workspace))
        let device = UInt64(truncatingIfNeeded: workspace.info.st_dev)
        // The source's parent, reached by descriptor without following links.
        let sourceParent: OwnedDescriptor
        let sourceName: String
        if let last = source.last {
            sourceParent = try descend(
                workspace.descriptor.raw, through: source.dropLast(), device: device, create: false)
            sourceName = last
        } else {
            // `.`: the workspace root, opened again through its parent.
            let url = URL(fileURLWithPath: workspaceNode.path)
            let above = try openResolvedDirectory(
                url.deletingLastPathComponent().path, display: escaped(request.workspace))
            sourceParent = above.descriptor
            sourceName = url.lastPathComponent
        }
        var planner = TreePlanner(
            limits: request.limits, gitignore: request.gitignore, label: source, device: device, refuseHardLinks: false
        )
        if let refusal = planner.planTop(parent: sourceParent.raw, name: sourceName) { throw refusal }
        let offenders = protectedDownloadEntries(planner.plan, topName: destination.name)
        if offenders.isEmpty == false { throw .protectedEntries(offenders) }
        let (existing, code) = lstatAt(parent.descriptor.raw, destination.name)
        guard existing == nil, code == ENOENT else {
            throw existing != nil ? .destinationExists(destinationDisplay) : .io(destinationDisplay, code)
        }
        request.afterPlan?()
        try requireStillAt(realParent, parent.info)
        let destinationDevice = UInt64(truncatingIfNeeded: parent.info.st_dev)
        return PreparedTransfer(
            sourceParent: sourceParent, sourceName: sourceName,
            destinationParent: parent.descriptor, destinationName: destination.name,
            destinationDevice: destinationDevice,
            destinationLabel: [realParent == "/" ? "" : escaped(realParent)], plan: planner.plan
        )
    }

    /// Opens `components` below `root` one directory at a time, never
    /// following a link, staying on `device`; `create` makes missing ones.
    private static func descend(
        _ root: Int32, through components: ArraySlice<String>, device: UInt64, create: Bool
    ) throws(WorkspaceTransferRefusal) -> OwnedDescriptor {
        guard var current = OwnedDescriptor(duplicating: root) else { throw .io(".", errno) }
        var walked: [String] = []
        for name in components {
            walked.append(name)
            let display = escaped(walked.joined(separator: "/"))
            var (found, code) = lstatAt(current.raw, name)
            if found == nil, code == ENOENT, create {
                if name.withCString({ mkdirat(current.raw, $0, 0o755) }) != 0, errno != EEXIST {
                    throw .io(display, errno)
                }
                (found, code) = lstatAt(current.raw, name)
            }
            guard let info = found else { throw code == ENOENT ? .missing(display) : .io(display, code) }
            switch NodeKind(info) {
            case .symlink: throw .symlink(display)
            case .file, .special: throw .destinationConflict(display)
            case .directory: break
            }
            guard let next = openDirectoryAt(current.raw, name) else { throw .io(display, errno) }
            guard let opened = fstatOf(next.raw), NodeIdentity(opened) == NodeIdentity(info),
                UInt64(truncatingIfNeeded: opened.st_dev) == device
            else { throw .otherDevice(display) }
            current = next
        }
        return current
    }

    /// Entries that would land on a control or run-later path of the new
    /// directory (it may become a project root) or of its parent (the
    /// owner's destination may sit in one). At most 20 are named.
    static func protectedDownloadEntries(_ plan: TransferPlan, topName: String) -> [String] {
        var offenders: [String] = []
        for entry in plan.entries
        where isProtectedWorkspacePath(entry.path) || isProtectedWorkspacePath([topName] + entry.path) {
            offenders.append(escaped(([topName] + entry.path).joined(separator: "/")))
            if offenders.count == 20 { break }
        }
        return offenders
    }

    /// The pinned directory must still be what its resolved path names, or
    /// the tree around it moved while the transfer was planned.
    private static func requireStillAt(_ resolved: String, _ pinned: stat) throws(WorkspaceTransferRefusal) {
        let display = escaped(resolved)
        do throws(WorkspaceTransferRefusal) {
            let reopened = try openDirectoryNoFollow(resolved, display: display)
            guard NodeIdentity(reopened.info) == NodeIdentity(pinned) else { throw .changed(display) }
        } catch .io(let path, let code) {
            throw .io(path, code)
        } catch {
            throw .changed(display)
        }
    }

    private static func realpathString(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }

    private static func joined(_ parent: String, _ name: String) -> String {
        parent == "/" ? "/" + name : parent + "/" + name
    }
}
