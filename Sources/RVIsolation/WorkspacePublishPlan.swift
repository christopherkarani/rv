import Foundation

/// Why one name kept a publish from starting. Any rejection means nothing
/// was written to the saved tree.
struct WorkspacePublishRejection: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        /// The saved name is a different inode, or a file's link count changed.
        case inodeChanged
        /// The volume entry's kind differs from the saved inode's kind.
        case kindChanged
        /// A new or retargeted symlink is absolute, or resolves outside the
        /// workspace root.
        case symlinkEscapesWorkspace
        /// A removed directory holds a saved name the snapshot does not own.
        case unexpectedNameInRemovedDirectory
        /// The entry could not be read, or its staging name is taken.
        case unreadable
        /// The volume holds two names that differ only by case (`a.txt` and
        /// `A.txt`), and the case-insensitive saved tree can hold only one.
        case caseCollision
        /// The volume entry is a FIFO, socket, or device node, which publish
        /// does not copy.
        case unsupportedFileType
        /// The box changed it, and so did someone else in the project, since
        /// the box opened. Only where the project stays in reach meanwhile
        /// (Linux).
        case changedInProject
        /// The folder at the project's path is not the one the box opened.
        case projectMoved
        /// rv could not end every program of the box.
        case programsLeft
    }

    var relative: String
    var reason: Reason
}

/// What the last publish left in the saved tree.
enum WorkspacePublishOutcome: Equatable, Sendable {
    case notRun
    /// Every step applied. `leftovers` are host paths of rollback material
    /// that could not be deleted; the published tree itself is complete.
    case committed(leftovers: [String])
    /// Validation refused the publish. Nothing was written.
    case rejected([WorkspacePublishRejection])
    /// A step failed after earlier steps applied. Every applied step was
    /// undone; the saved tree is what it was before the publish.
    case rolledBack(failedAt: String)
    /// A step failed and these saved names could not be put back. Every
    /// other name is as it was before the publish.
    case residual(failedAt: String, unrestored: [String])
    /// The copy clock stopped after steps applied. The workspace rename is
    /// fenced and recovery resumes the publish forward.
    case interrupted(at: String)
}

extension WorkspacePublishOutcome {
}

extension WorkspacePublishRejection.Reason {
    /// Operator-facing phrase completing "<path> ...".
    var operatorPhrase: String {
        switch self {
        case .inodeChanged:
            "was replaced in the hidden original while the workspace was open (for example by git in a shell still inside the old directory)"
        case .kindChanged:
            "changed between file, directory, and symlink"
        case .symlinkEscapesWorkspace:
            "is a symlink that points outside the workspace"
        case .unexpectedNameInRemovedDirectory:
            "was removed by the agent but holds names added outside the workspace"
        case .unreadable:
            "could not be read"
        case .caseCollision:
            "differs from another name only by case, which the project's filesystem cannot hold"
        case .unsupportedFileType:
            "is a FIFO, socket, or device file, which publish does not copy"
        case .changedInProject:
            "changed in the box and in the project while the box was open"
        case .projectMoved:
            "is no longer the folder the box was opened from"
        case .programsLeft:
            "may still be written by a program of the box that rv could not end"
        }
    }
}

extension WorkspacePublishOutcome {
    /// One sentence for the operator: what the saved tree holds now and the
    /// first name that stopped the publish.
    var operatorSummary: String {
        switch self {
        case .rejected(let rejections) where rejections.isEmpty == false:
            let first = rejections[0]
            let more = rejections.count > 1 ? " (and \(rejections.count - 1) more)" : ""
            return "nothing was published and the project directory is unchanged: \(first.relative) \(first.reason.operatorPhrase)\(more)"
        case .rolledBack(let failedAt):
            return "nothing was published and the project directory is unchanged: writing \(failedAt) failed and every change was rolled back"
        case .residual(let failedAt, let unrestored):
            return "writing \(failedAt) failed and \(unrestored.count) name(s) in the project directory could not be rolled back, first \(unrestored.first ?? "")"
        case .interrupted(let at):
            return "the publish stopped at \(at) and will resume on the next start"
        case .notRun, .rejected, .committed:
            return "nothing was published and the project directory is unchanged: the workspace volume could not be read"
        }
    }
}

/// Test seam: return true to fail commit step `index` (naming `relative`)
/// as a finished failure.
enum WorkspacePublishFaults {
    @TaskLocal static var commitFault: (@Sendable (_ index: Int, _ relative: String) -> Bool)?

    /// Where a landing on Linux can be cut short, besides before a step.
    enum Moment: Equatable, Sendable {
        case staged, recorded, taken(String), stepped, forgotten, undoing(String)
    }

    /// A test that never returns from this leaves the disk as a crash would.
    @TaskLocal static var reached: (@Sendable (Moment) -> Void)?
}

/// The symlinks of the tree being published (workspace-relative name to
/// target), with the case-folded names kept for the case-collision check.
struct WorkspaceLinkTable: Sendable {
    let targets: [String: String]
    private let foldedNames: Set<String>

    init(_ targets: [String: String]) {
        self.targets = targets
        foldedNames = Set(targets.keys.map { $0.lowercased() })
    }

    /// True when `path` names no link exactly but would on a case-insensitive
    /// volume. The saved tree is usually APFS, so there it IS that link.
    func collidesOnlyByCase(_ path: String) -> Bool {
        targets[path] == nil && foldedNames.contains(path.lowercased())
    }
}

/// Whether `target`, stored in the symlink at workspace-relative `link`,
/// resolves inside the workspace root.
///
/// Resolution is lexical from the link's directory. A component that names
/// another symlink in `links` (workspace-relative name to target, the tree
/// being published) is resolved through that link, so `y -> p/..` with
/// `p -> .` is refused. A component that matches a link only by case is
/// refused too: the saved tree may be case-insensitive, where `P/..` goes
/// through `p`. Absolute targets, empty targets, a `..` above the root, and
/// more than 32 link hops are refused.
func workspaceSymlinkTargetStaysInside(
    link: String,
    target: String,
    links: WorkspaceLinkTable
) -> Bool {
    var hops = 32
    let base = link.split(separator: "/").dropLast().map(String.init)
    return resolveInsideWorkspace(base: base, target: target, links: links, hops: &hops) != nil
}

func workspaceSymlinkTargetStaysInside(
    link: String,
    target: String,
    links: [String: String]
) -> Bool {
    workspaceSymlinkTargetStaysInside(link: link, target: target, links: WorkspaceLinkTable(links))
}

private func resolveInsideWorkspace(
    base: [String],
    target: String,
    links: WorkspaceLinkTable,
    hops: inout Int
) -> [String]? {
    guard target.isEmpty == false, target.hasPrefix("/") == false else { return nil }
    var stack = base
    for part in target.split(separator: "/").map(String.init) {
        switch part {
        case ".":
            continue
        case "..":
            guard stack.isEmpty == false else { return nil }
            stack.removeLast()
        default:
            stack.append(part)
            let path = stack.joined(separator: "/")
            guard links.collidesOnlyByCase(path) == false else { return nil }
            guard let next = links.targets[path] else { continue }
            hops -= 1
            guard hops > 0 else { return nil }
            stack.removeLast()
            guard let resolved = resolveInsideWorkspace(
                base: stack,
                target: next,
                links: links,
                hops: &hops
            ) else { return nil }
            stack = resolved
        }
    }
    return stack
}

/// Deterministic staging name for a new file published as `name`. It sits in
/// the destination's directory so the install rename is atomic, and a
/// resumed publish finds a stale stage by name.
func workspacePublishStageName(for name: String) -> String {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in name.utf8 {
        hash ^= UInt64(byte)
        hash = hash &* 0x0000_0100_0000_01b3
    }
    let hex = String(hash, radix: 16)
    return ".rv-ps-" + String(repeating: "0", count: 16 - hex.count) + hex
}
