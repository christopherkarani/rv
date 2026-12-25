#if os(macOS) || os(Linux)
import Foundation
import RVDomain

/// What every name was when a box opened, on disk for a recovery and for the
/// review (`BoxSnapshot`, which reads the first five of each entry).
struct ProjectCopySnapshot: Codable, Equatable {
    struct Entry: Codable, Equatable {
        // The project's own file, as in a Mac workspace's snapshot.
        var path: String
        var device: UInt64
        var inode: UInt64
        var linkCount: UInt64
        var kind: String
        var project: ProjectFileStamp
        var copy: ProjectFileStamp
        var staged: String?
    }

    var entries: [Entry]

    init(_ baseline: [String: ProjectBaseline]) {
        entries = baseline.sorted { $0.key < $1.key }.map { path, was in
            Entry(
                path: path, device: was.project.device, inode: was.project.inode, linkCount: was.project.links,
                kind: was.project.kind.recordedName, project: was.project, copy: was.copy, staged: was.staged)
        }
    }

    /// Nil when two entries give one name.
    var baseline: [String: ProjectBaseline]? {
        let pairs = entries.map { ($0.path, ProjectBaseline(project: $0.project, copy: $0.copy, staged: $0.staged)) }
        let named = Dictionary(pairs, uniquingKeysWith: { first, _ in first })
        return named.count == entries.count ? named : nil
    }

    func write(to url: URL) -> Result<(device: UInt64, inode: UInt64), IsolationApplyError> {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return .failure(.sessionRecordFailed) }
        return WorkspaceRecovery.writeExclusiveFile(data, to: url)
    }
}

extension ProjectFileStamp.Kind {
    fileprivate var recordedName: String {
        switch self {
        case .file: "regular"
        case .folder: "directory"
        case .link: "symlink"
        }
    }
}

/// A list of numbers: a project has many files.
extension ProjectFileStamp: Codable {
    init(from decoder: Decoder) throws {
        var list = try decoder.unkeyedContainer()
        kind = try list.decode(Kind.self)
        device = try list.decode(UInt64.self)
        inode = try list.decode(UInt64.self)
        links = try list.decode(UInt64.self)
        mode = try list.decode(UInt32.self)
        size = try list.decode(Int64.self)
        written = Moment(seconds: try list.decode(Int64.self), nanoseconds: try list.decode(Int64.self))
        changed = Moment(seconds: try list.decode(Int64.self), nanoseconds: try list.decode(Int64.self))
        guard list.isAtEnd else {
            throw DecodingError.dataCorruptedError(in: list, debugDescription: "more than one stamp's numbers")
        }
    }

    func encode(to encoder: Encoder) throws {
        var list = encoder.unkeyedContainer()
        try list.encode(kind)
        try list.encode(device)
        try list.encode(inode)
        try list.encode(links)
        try list.encode(mode)
        try list.encode(size)
        for moment in [written, changed] {
            try list.encode(moment.seconds)
            try list.encode(moment.nanoseconds)
        }
    }
}

extension ProjectFileStamp.Kind: Codable {}
#endif
