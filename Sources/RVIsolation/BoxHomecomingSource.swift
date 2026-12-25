#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Where an open box's two trees are, read from the workspace lifecycle log
/// with the identities the host recorded when the box started.
///
/// On the Mac the box's volume is mounted over the project, and the project
/// as it was is hidden beside it. On Linux the project stays where it is, in
/// use, and the box has a private copy (`copy`).
public struct BoxHomecomingSource: Equatable, Sendable {
    /// A copy of the project in rv's own folder.
    struct PrivateCopy: Equatable, Sendable {
        var identity: WorkspaceCopyIdentity
        var snapshotPath: String
        var snapshotInode: UInt64
    }

    /// The project folder. On the Mac it shows the box while that is open.
    public var project: String
    /// The project's side: as it was, `<parent>/.rv-saved-<token>`, or the
    /// project itself where it stays in use.
    public var savedRoot: String
    /// When the box started: edits to the project's side after this are yours.
    public var startedAt: Date
    /// The project side's device and inode, as recorded.
    public var saved: (device: UInt64, inode: UInt64)?
    /// The box volume's device, as recorded.
    public var volumeDevice: UInt64?
    /// Every saved name's identity when the box started.
    public var snapshot: BoxSnapshot?
    /// Nil where the box's volume takes the project's place.
    var copy: PrivateCopy?

    /// The folder with the box's files.
    public var boxRoot: String { copy?.identity.path ?? project }

    public init(
        project: String, savedRoot: String, startedAt: Date,
        saved: (device: UInt64, inode: UInt64)? = nil, volumeDevice: UInt64? = nil, snapshot: BoxSnapshot? = nil
    ) {
        self.project = project
        self.savedRoot = savedRoot
        self.startedAt = startedAt
        self.saved = saved
        self.volumeDevice = volumeDevice
        self.snapshot = snapshot
    }

    public static func == (lhs: BoxHomecomingSource, rhs: BoxHomecomingSource) -> Bool {
        lhs.project == rhs.project && lhs.savedRoot == rhs.savedRoot && lhs.startedAt == rhs.startedAt
            && lhs.saved?.device == rhs.saved?.device && lhs.saved?.inode == rhs.saved?.inode
            && lhs.volumeDevice == rhs.volumeDevice && lhs.snapshot == rhs.snapshot && lhs.copy == rhs.copy
    }

    /// Whether `boxRoot` is still the recorded volume (or copy) and the
    /// project's side the recorded folder. rv writes in neither unless both
    /// are.
    public func rootsMatch(boxRoot: String) -> Bool {
        var info = stat()
        if let copy {
            guard boxRoot == copy.identity.path, isThere(copy) else { return false }
        } else if let volumeDevice {
            guard stat(boxRoot, &info) == 0, UInt64(info.st_dev) == volumeDevice else { return false }
        }
        if let saved {
            guard lstat(savedRoot, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                UInt64(info.st_dev) == saved.device, UInt64(info.st_ino) == saved.inode
            else { return false }
        }
        return true
    }

    /// The `created` record of `workspace`. The saved tree it names must
    /// sit beside the project under rv's `.rv-saved-` name, or be the project
    /// itself where the record names a copy of it that is rv's; anything else
    /// is not trusted as the project's past.
    static func find(workspace: UUID, in records: [WorkspaceLifecycleRecord]) -> BoxHomecomingSource? {
        guard let created = records.last(where: { $0.kind == .created && $0.workspace == workspace }),
            let identity = created.identity
        else { return nil }
        let saved = identity.savedPath
        let project = created.originalPath
        guard project.hasPrefix("/"), project.contains("\0") == false, saved.contains("\0") == false else { return nil }
        var source = BoxHomecomingSource(
            project: project, savedRoot: saved, startedAt: created.recordedAt,
            saved: (identity.savedDevice, identity.savedInode), volumeDevice: identity.volumeDevice)
        if let copy = identity.copy {
            source.copy = PrivateCopy(
                identity: copy, snapshotPath: identity.snapshotPath, snapshotInode: identity.snapshotInode)
            return saved == project && source.isOurs ? source : nil
        }
        guard BoxPath.parent(saved) == BoxPath.parent(project), BoxPath.name(saved).hasPrefix(".rv-saved-") else {
            return nil
        }
        return source
    }

    /// `find`, from the lifecycle log at `lifecycleLog`, with the snapshot
    /// it names. Nil when the snapshot is recorded but can't be read as
    /// the recorded file: without it rv can't tell what publish refuses.
    public static func read(workspace: UUID, lifecycleLog: URL) -> BoxHomecomingSource? {
        let records = WorkspaceLifecycleLog.records(at: lifecycleLog)
        guard var source = find(workspace: workspace, in: records) else { return nil }
        // Its review reads the snapshot itself: it holds more than these.
        guard source.copy == nil else { return source }
        guard let identity = records.last(where: { $0.kind == .created && $0.workspace == workspace })?.identity,
            let snapshot = BoxSnapshot.read(
                path: identity.snapshotPath, device: identity.snapshotDevice, inode: identity.snapshotInode)
        else { return nil }
        source.snapshot = snapshot
        return source
    }

    #if os(macOS) || os(Linux)
    /// `read`, from this account's lifecycle log.
    public static func live(workspace: UUID) -> BoxHomecomingSource? {
        guard let directory = WorkspaceHostLocation.configurationDirectory() else { return nil }
        return read(workspace: workspace, lifecycleLog: WorkspaceHostLocation.lifecycleLog(in: directory))
    }
    #endif
}

/// What a landing asks about the two trees. Where the project stays in use,
/// only what the box changed matters: publishing compares content there, and
/// leaves everything else in the project alone.
extension BoxHomecomingSource {
    public typealias Failure = BoxHomecomingScan.Failure

    /// Everything the box would bring home.
    public func review(boxRoot: String) -> Result<BoxReview, Failure> {
        #if os(Linux)
        if let copy { return ProjectCopyReview.review(recovery(copy), startedAt: startedAt) }
        #endif
        return BoxHomecomingScan.review(
            savedRoot: savedRoot, boxRoot: boxRoot, startedAt: startedAt, snapshot: snapshot)
    }

    /// The names publish would refuse because they are another file now.
    /// None where the project stays in use: many programs save that way.
    public func replaced() -> Result<[String], Failure> {
        guard copy == nil, let snapshot else { return .success([]) }
        return BoxHomecomingScan.replaced(savedRoot: savedRoot, snapshot: snapshot)
    }

    /// The project's side before a landing, for `edited(since:boxRoot:)`.
    /// Nil where it stays in use.
    public func state() -> Result<BoxTreeState?, Failure> {
        copy == nil ? BoxHomecomingScan.state(savedRoot).map(Optional.some) : .success(nil)
    }

    /// The names you edited while the box landed, so that publishing would
    /// write over them or refuse. The box is ready to publish otherwise.
    public func edited(since earlier: BoxTreeState?, boxRoot: String) -> Result<[String], Failure> {
        guard let earlier else {
            return review(boxRoot: boxRoot).map { ($0.yours.map(\.relative) + $0.blocked).sorted() }
        }
        return BoxHomecomingScan.state(savedRoot).map { $0.changed(since: earlier) }
    }

    #if os(Linux)
    private func recovery(_ copy: PrivateCopy) -> ProjectCopyRecovery {
        ProjectCopyRecovery(
            project: project, copy: copy.identity, snapshotPath: copy.snapshotPath, snapshotInode: copy.snapshotInode)
    }

    private var isOurs: Bool { copy.map { recovery($0).isOurs } ?? false }
    private func isThere(_ copy: PrivateCopy) -> Bool { recovery(copy).isThere }
    #else
    /// Only Linux gives a box a folder of its own.
    private var isOurs: Bool { false }
    private func isThere(_: PrivateCopy) -> Bool { false }
    #endif
}
