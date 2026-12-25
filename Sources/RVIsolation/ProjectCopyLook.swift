#if os(Linux)
import CRVLinux
import Glibc
import RVDomain
import RVIsolationCore

/// The project as it is now, open. Its owner may be at work in it.
///
/// Every path is walked from the open folder one name at a time, never
/// through a link, off the project's file system, or into another checkout.
/// The descriptor is on loan.
struct LiveProject {
    let folder: Int32
    let device: UInt64

    enum Reach: ~Copyable {
        case there(ProjectTree.Place)
        case missing
        case outOfReach
    }

    /// Finds the folder `relative` is in.
    func reach(_ relative: String) -> Reach {
        var parts = relative.split(separator: "/").map(String.init)
        guard let name = parts.popLast(), var folder = ProjectTree.openFolder(".", in: folder) else {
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
        return .there(ProjectTree.Place(folder: folder, name: name))
    }

    func place(_ relative: String) -> ProjectTree.Place? {
        switch reach(relative) {
        case .there(let place): place
        case .missing: nil
        case .outOfReach: nil
        }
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

    fileprivate func names(_ relative: String) -> ProjectFolderNames? {
        guard let place = place(relative), let folder = ProjectTree.openFolder(place.name, in: place.folder.raw),
            case .success(let listing) = ProjectTree.list(folder.raw, device: device, isRoot: false)
        else { return nil }
        return ProjectFolderNames(
            names: listing.entries.map(\.name) + listing.leftOut.map(\.name) + listing.buildFolders,
            buildFolders: Set(listing.buildFolders), isOtherCheckout: listing.isOtherCheckout)
    }

    /// Of the nearest folder that is there: a new one takes after it. A file
    /// system that does not say is taken to fold.
    fileprivate func foldsCase(_ relative: String) -> Bool {
        var folder = relative
        while folder.isEmpty == false {
            if let place = place(folder), let open = ProjectTree.openFolder(place.name, in: place.folder.raw) {
                return rv_linux_folds_case(open.raw) != 0
            }
            folder = folder.folderOfRelativePath
        }
        return rv_linux_folds_case(self.folder) != 0
    }
}

/// The project and the box's copy, open while rv compares them. Only rv
/// writes in the copy, so a name that can't be reached there is an error,
/// whatever the reason.
struct ProjectCopyLook {
    let project: LiveProject
    let box: Int32

    var facts: ProjectCopyFacts {
        ProjectCopyFacts(
            project: project.find, sameContent: sameContent, staged: staged, folder: project.names,
            foldsCase: project.foldsCase, shouldStop: { blockingWorkIsCancelled() })
    }

    private func staged(_ relative: String, _ side: ProjectSide) -> String? {
        let place = side == .project ? project.place(relative) : ProjectTree.place(relative, under: box)
        guard let place, let file = ProjectTree.openFile(place.name, in: place.folder.raw) else { return nil }
        return GitIndex.digest(of: file.raw)
    }

    private func sameContent(_ relative: String) -> Bool? {
        guard let mine = project.place(relative), let theirs = ProjectTree.place(relative, under: box),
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
}
#endif
