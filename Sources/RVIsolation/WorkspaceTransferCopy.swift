#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVFileStore
import RVIsolationCore

// MARK: - Copying (planning and paths: WorkspaceTransfer.swift)

private enum DestinationMode {
    /// Upload into the workspace: an existing directory is merged, an
    /// existing non-directory name is unlinked (never followed) and recreated.
    case replace
    /// Download to the host: every name is created fresh (`O_EXCL`).
    case createOnly
}

private struct TreeCopier: ~Copyable {
    let prepared: PreparedTransfer
    let mode: DestinationMode
    let limits: WorkspaceTransferLimits
    var copied: UInt64 = 0
    /// This copy created the top (a download's new destination). Only then
    /// may a failed download remove it.
    private(set) var createdTop = false

    func display(_ path: [String]) -> String {
        let top = prepared.destinationName.map { [$0] } ?? []
        return WorkspaceTransfer.escaped((prepared.destinationLabel + top + path).joined(separator: "/"))
    }

    /// Copies the planned entries in order (each directory precedes its contents).
    mutating func run() -> WorkspaceTransferRefusal? {
        // Open directory pairs for the current chain: index k holds the
        // directory at depth k (the top is depth 0).
        var sources = DescriptorStack()
        var destinations = DescriptorStack()
        for entry in prepared.plan.entries {
            sources.truncate(to: entry.path.count)
            destinations.truncate(to: entry.path.count)
            let sourceParent = entry.path.isEmpty ? prepared.sourceParent.raw : sources[entry.path.count - 1]
            let sourceName = entry.path.last ?? prepared.sourceName
            let destinationParent = entry.path.isEmpty ? prepared.destinationParent.raw : destinations[entry.path.count - 1]
            let destinationName = entry.path.last ?? prepared.destinationName
            if entry.isDirectory {
                guard let source = openDirectoryAt(sourceParent, sourceName),
                    let info = fstatOf(source.raw), NodeIdentity(info) == entry.identity
                else { return .changed(display(entry.path)) }
                do throws(WorkspaceTransferRefusal) {
                    destinations.push(try makeDirectory(destinationParent, destinationName, path: entry.path))
                } catch {
                    return error
                }
                sources.push(source)
            } else if let refusal = copyFile(entry, from: sourceParent, sourceName, to: destinationParent, destinationName) {
                return refusal
            }
        }
        return nil
    }

    /// A name that appeared after planning: someone else's; never removed.
    private func existed(_ path: [String]) -> WorkspaceTransferRefusal {
        path.isEmpty ? .destinationExists(display(path)) : .changed(display(path))
    }

    private mutating func makeDirectory(
        _ parent: Int32, _ name: String?, path: [String]
    ) throws(WorkspaceTransferRefusal) -> OwnedDescriptor {
        guard let name else {
            guard let same = OwnedDescriptor(duplicating: parent) else { throw .io(display(path), errno) }
            return same
        }
        if name.withCString({ mkdirat(parent, $0, 0o755) }) != 0 {
            let code = errno
            guard code == EEXIST, mode == .replace else { throw code == EEXIST ? existed(path) : .io(display(path), code) }
            let (found, _) = lstatAt(parent, name)
            switch found.map(NodeKind.init) {
            case .directory?: break
            case .symlink?: throw .symlink(display(path))
            default: throw .destinationConflict(display(path))
            }
        } else if path.isEmpty, mode == .createOnly {
            createdTop = true
        }
        guard let directory = openDirectoryAt(parent, name) else {
            throw errno == ELOOP ? .symlink(display(path)) : .io(display(path), errno)
        }
        guard let info = fstatOf(directory.raw), UInt64(truncatingIfNeeded: info.st_dev) == prepared.destinationDevice
        else { throw .otherDevice(display(path)) }
        return directory
    }

    private mutating func copyFile(
        _ entry: PlannedEntry, from sourceParent: Int32, _ sourceName: String,
        to destinationParent: Int32, _ destinationName: String?
    ) -> WorkspaceTransferRefusal? {
        guard let destinationName else { return .unsafePath(".") }
        guard let source = OwnedDescriptor(
            sourceName.withCString { openat(sourceParent, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }),
            let info = fstatOf(source.raw), NodeKind(info) == .file, NodeIdentity(info) == entry.identity else {
            return .changed(display(entry.path))
        }
        if mode == .replace {
            let (found, _) = lstatAt(destinationParent, destinationName)
            if let existing = found {
                guard NodeKind(existing) != .directory else { return .destinationConflict(display(entry.path)) }
                if destinationName.withCString({ unlinkat(destinationParent, $0, 0) }) != 0, errno != ENOENT {
                    return .io(display(entry.path), errno)
                }
            }
        }
        let permissions: mode_t = entry.executable ? 0o755 : 0o644
        guard let destination = OwnedDescriptor(destinationName.withCString {
            openat(destinationParent, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, permissions)
        }) else {
            return errno == EEXIST ? existed(entry.path) : .io(display(entry.path), errno)
        }
        if entry.path.isEmpty, mode == .createOnly { createdTop = true }
        switch copyAll(from: source.raw, to: destination.raw, limit: Int(clamping: limits.maxBytes - copied)) {
        case .copied(let count):
            copied += UInt64(count)
            return nil
        case .tooLarge: return .tooLarge(limits.maxBytes)
        case .failed(let code): return .io(display(entry.path), code)
        }
    }
}

extension WorkspaceTransfer {
    static func copyUpload(_ prepared: consuming PreparedTransfer, limits: WorkspaceTransferLimits) -> Result<WorkspaceTransferSummary, WorkspaceTransferRefusal> {
        var copier = TreeCopier(prepared: prepared, mode: .replace, limits: limits)
        if let refusal = copier.run() { return .failure(refusal) }
        return .success(summary(copier.prepared.plan, copied: copier.copied))
    }

    static func copyDownload(_ prepared: consuming PreparedTransfer, limits: WorkspaceTransferLimits) -> Result<WorkspaceTransferSummary, WorkspaceTransferRefusal> {
        var copier = TreeCopier(prepared: prepared, mode: .createOnly, limits: limits)
        if let refusal = copier.run() {
            // Only a top this copy created, and so everything under it, is ours.
            if copier.createdTop, let name = copier.prepared.destinationName {
                removeTree(copier.prepared.destinationParent.raw, name)
            }
            return .failure(refusal)
        }
        return .success(summary(copier.prepared.plan, copied: copier.copied))
    }

    private static func summary(_ plan: TransferPlan, copied: UInt64) -> WorkspaceTransferSummary {
        let planned = plan.summary
        return WorkspaceTransferSummary(files: planned.files, directories: planned.directories, bytes: copied, ignored: planned.ignored)
    }

    /// Removes `name` below `parent` without following links.
    private static func removeTree(_ parent: Int32, _ name: String) {
        let (found, _) = lstatAt(parent, name)
        guard let info = found else { return }
        if NodeKind(info) == .directory {
            if let directory = openDirectoryAt(parent, name) {
                var children: [[UInt8]] = []
                if case .names(let listed) = directoryNames(directory.raw) { children = listed }
                for child in children {
                    if let childName = String(validating: child, as: UTF8.self) { removeTree(directory.raw, childName) }
                }
            }
            _ = name.withCString { unlinkat(parent, $0, AT_REMOVEDIR) }
        } else {
            _ = name.withCString { unlinkat(parent, $0, 0) }
        }
    }
}
