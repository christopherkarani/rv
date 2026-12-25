#if os(Linux)
import CRVLinux
import Glibc
import RVDomain
import RVIsolationCore

/// The project and the box's copy, open while one publish reads them.
///
/// Every path is walked from the open folder one name at a time, never
/// through a link, off the project's file system, or into another checkout.
/// The descriptors are on loan from the publish that made this.
struct ProjectCopyLook {
    let project: Int32
    let box: Int32
    let device: UInt64

    /// The folder a name is in, open.
    struct Place: ~Copyable {
        let folder: OwnedDescriptor
        let name: String
    }

    enum Reach: ~Copyable {
        case there(Place)
        case missing
        case outOfReach
    }

    /// Finds the folder `relative` is in, in the project.
    func reach(_ relative: String) -> Reach {
        var parts = relative.split(separator: "/").map(String.init)
        guard let name = parts.popLast(), var folder = ProjectTree.openFolder(".", in: project) else {
            return .outOfReach
        }
        for part in parts {
            guard let next = ProjectTree.openFolder(part, in: folder.raw) else {
                return errno == ENOENT ? .missing : .outOfReach
            }
            guard let info = ProjectTree.info(next.raw), UInt64(info.st_dev) == device,
                ProjectTree.holdsOtherCheckout(next.raw) == false
            else { return .outOfReach }
            folder = next
        }
        return .there(Place(folder: folder, name: name))
    }

    func place(_ relative: String) -> Place? {
        switch reach(relative) {
        case .there(let place): place
        case .missing: nil
        case .outOfReach: nil
        }
    }

    var facts: ProjectCopyFacts {
        ProjectCopyFacts(
            project: find, sameContent: sameContent, folder: names, foldsCase: foldsCase,
            shouldStop: { blockingWorkIsCancelled() })
    }

    func find(_ relative: String) -> ProjectName {
        switch reach(relative) {
        case .missing: return .missing
        case .outOfReach: return .outOfReach
        case .there(let place):
            guard let info = ProjectTree.info(place.name, in: place.folder.raw) else {
                return errno == ENOENT ? .missing : .outOfReach
            }
            guard UInt64(info.st_dev) == device, let stamp = ProjectFileStamp(info) else { return .outOfReach }
            return .found(stamp)
        }
    }

    /// The box's own folder of a name. Only rv writes in the copy, so a name
    /// that can't be reached there is an error, whatever the reason.
    func boxPlace(_ relative: String) -> Place? {
        var parts = relative.split(separator: "/").map(String.init)
        guard let name = parts.popLast(), var folder = ProjectTree.openFolder(".", in: box) else { return nil }
        for part in parts {
            guard let next = ProjectTree.openFolder(part, in: folder.raw) else { return nil }
            folder = next
        }
        return Place(folder: folder, name: name)
    }

    private func sameContent(_ relative: String) -> Bool? {
        guard let mine = place(relative), let theirs = boxPlace(relative),
            let info = ProjectTree.info(mine.name, in: mine.folder.raw)
        else { return nil }
        if info.st_mode & S_IFMT == S_IFLNK {
            guard let left = ProjectTree.linkTarget(mine.name, in: mine.folder.raw),
                let right = ProjectTree.linkTarget(theirs.name, in: theirs.folder.raw)
            else { return nil }
            return left == right
        }
        guard let left = ProjectTree.openFile(mine.name, in: mine.folder.raw),
            let right = ProjectTree.openFile(theirs.name, in: theirs.folder.raw),
            let sizes = ProjectTree.info(left.raw), let other = ProjectTree.info(right.raw)
        else { return nil }
        return sizes.st_size == other.st_size ? Self.sameBytes(left.raw, right.raw) : false
    }

    private static func sameBytes(_ left: Int32, _ right: Int32) -> Bool? {
        let size = 256 << 10
        var one = [UInt8](repeating: 0, count: size)
        var other = one
        var offset = 0
        while true {
            if blockingWorkIsCancelled() { return nil }
            let count = pread(left, &one, size, off_t(offset))
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            var got = 0
            // A regular file gives all that is asked, or ends.
            repeat { got = pread(right, &other, size, off_t(offset)) } while got < 0 && errno == EINTR
            guard got >= 0 else { return nil }
            guard count == got, one[..<count] == other[..<count] else { return false }
            if count == 0 { return true }
            offset += count
        }
    }

    private func names(_ relative: String) -> ProjectFolderNames? {
        guard let place = place(relative), let folder = ProjectTree.openFolder(place.name, in: place.folder.raw),
            case .success(let listing) = ProjectTree.list(folder.raw, device: device, isRoot: false)
        else { return nil }
        return ProjectFolderNames(
            names: listing.entries.map(\.name) + listing.leftOut.map(\.name) + listing.buildFolders,
            buildFolders: Set(listing.buildFolders), isOtherCheckout: listing.isOtherCheckout)
    }

    /// Of the nearest folder that is there: a new one takes after it. A file
    /// system that does not say is taken to fold.
    private func foldsCase(_ relative: String) -> Bool {
        var folder = relative
        while folder.isEmpty == false {
            if let place = place(folder), let open = ProjectTree.openFolder(place.name, in: place.folder.raw) {
                return rv_linux_folds_case(open.raw) != 0
            }
            folder = folder.folderOfRelativePath
        }
        return rv_linux_folds_case(project) != 0
    }
}
#endif
