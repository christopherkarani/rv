#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// `rv undo` for a landing: the project goes back to how it was before the
/// box's work landed. What the box added or changed goes to a new trash
/// entry as it is now (so an edit you made since is not lost either), and
/// the project's own copies kept in `before/` go back in place.
///
/// Every write goes through folder descriptors opened `O_NOFOLLOW`
/// (``BoxFolder``), so a link the box landed can't steer a restore outside
/// the project.
public enum BoxLandingUndo {
    public enum Outcome: Equatable, Sendable {
        /// `files` went back; the box's versions are in `trash`.
        case undone(files: Int, trash: BoxTrashEntry?)
        /// The landing's trash entry is gone (emptied after 7 days).
        case expired
        /// A step failed on `path`; the steps before it ran.
        case failed(path: String)
    }

    /// The files undo would put back, for the question; nil once expired.
    public static func files(_ record: BoxLandingRecord) -> [String]? {
        guard let entry = record.undo, let manifest = BoxLandingManifest.read(entry: entry) else { return nil }
        return (manifest.added + manifest.restored).sorted()
    }

    public static func undo(_ record: BoxLandingRecord, trash: BoxTrash, log: BoxLandingLog, now: Date) -> Outcome {
        guard let entry = record.undo, let manifest = BoxLandingManifest.read(entry: entry) else { return .expired }
        let project = record.project
        let before = entry + "/" + BoxLandingManifest.beforeFolder
        var after: BoxTrashEntry?
        // `relative` as it is now, copied to the trash before it goes.
        func keepAfter(_ relative: String) -> Bool {
            if after == nil, case .success(let made) = trash.makeEntry(from: project, now: now) { after = made }
            guard let after else { return false }
            return BoxHomecomingApply.copy(
                relative, from: project, to: after.path + "/" + BoxTrash.copiesFolder, as: relative,
                folders: .private, replacing: false)
        }
        // What the box added: copied to the trash, then removed.
        for relative in manifest.added {
            guard BoxHomecomingScan.entry(at: project + "/" + relative) != nil else { continue }
            guard keepAfter(relative), BoxHomecomingApply.removeName(relative, boxRoot: project)
            else { return .failed(path: relative) }
        }
        // Your copies back in place, over what is there once the trash has
        // it; missing folders made 0755.
        let made = BoxFolder.Made()
        for relative in manifest.restored {
            if BoxHomecomingScan.entry(at: project + "/" + relative) != nil, keepAfter(relative) == false {
                return .failed(path: relative)
            }
            guard BoxHomecomingApply.copy(
                relative, from: before, to: project, as: relative, folders: .like(before), replacing: true, made: made)
            else { return .failed(path: relative) }
        }
        let depth: (String) -> Int = { $0.split(separator: "/").count }
        for relative in made.paths.sorted(by: { depth($0) > depth($1) }) {
            _ = BoxFolder.with(relative, in: project, making: .existing) { fchmod($0, 0o755) == 0 }
        }
        // Folders the box made, deepest first, once empty; one you put
        // something in since stays.
        for relative in manifest.addedFolders.sorted(by: { depth($0) > depth($1) }) {
            _ = BoxHomecomingApply.removeFolder(relative, boxRoot: project)
        }
        log.markUndone(record)
        return .undone(files: manifest.added.count + manifest.restored.count, trash: after)
    }
}
