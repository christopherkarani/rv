import Foundation

/// Where a cage's disk image lives and how big it may grow (box-first plan
/// 7.2 and 7.5). Pure values; `prepareFolder` is the one effect.
///
/// 7.2: images used to sit in the per-user temp folder, which the cage
/// grants read-write (R3 in docs/security/runtime-boundary.md: SwiftBuild
/// falls back there), so one box could read or change another project's
/// image. They now live in rv's own folder, `~/.config/rv/boxes`, which no
/// cage profile grants (`SeatbeltProfile` reads nothing in the home folder
/// beyond the box's own developer home). Each box's own temp folder is its
/// developer home's `tmp`, which `TMPDIR` names.
///
/// 7.5: the image is sparse, so its size is a ceiling, not a cost: blocks
/// are taken as files are written. The old ceiling (twice the project plus
/// 1 GB) filled on a fresh clone's first install or build. The ceiling is
/// now generous, and never more than three quarters of the free space, so
/// a runaway build fills the box before it fills the Mac.
public enum CageImagePlan {
    /// The folder under rv's configuration folder.
    public static let folderName = "boxes"

    /// `~/.config/rv/boxes` for a configuration folder `~/.config/rv`.
    public static func folder(configurationDirectory: URL) -> URL {
        configurationDirectory.appendingPathComponent(folderName, isDirectory: true)
    }

    /// The image for one box. The `rv-inode-` name is what leftovers,
    /// tidy and recovery match on, wherever the file sits.
    public static func imagePath(folder: URL, token: String) -> String {
        folder.appendingPathComponent("rv-inode-\(token).sparseimage").path
    }

    static let gibibyte: UInt64 = 1024 * 1024 * 1024
    /// The ceiling a box gets when the disk has room: enough for
    /// `node_modules`, `.build`, `target` and DerivedData of real projects.
    static let roomyCeiling: UInt64 = 64 * gibibyte

    /// The image ceiling in bytes.
    ///
    /// - Never below the old floor, twice the project plus 1 GiB, so no
    ///   project that started before fails to start now.
    /// - Up to `roomyCeiling` (or the floor, if larger) when the disk has
    ///   room.
    /// - At most three quarters of `freeBytes` when that is known, unless
    ///   the floor needs more.
    public static func ceilingBytes(projectBytes: UInt64, freeBytes: UInt64?) -> UInt64 {
        let doubled = projectBytes.multipliedReportingOverflow(by: 2)
        let floorSum = doubled.partialValue.addingReportingOverflow(gibibyte)
        let floor = doubled.overflow || floorSum.overflow ? UInt64.max : floorSum.partialValue
        let wanted = max(floor, roomyCeiling)
        guard let freeBytes else { return wanted }
        let spare = freeBytes / 4 * 3
        return max(floor, min(wanted, spare))
    }

    /// `hdiutil create -size <n>m`: megabytes, rounded up, at least 32.
    public static func megabytes(_ bytes: UInt64) -> Int {
        let mebibyte: UInt64 = 1024 * 1024
        let whole = bytes / mebibyte + (bytes % mebibyte == 0 ? 0 : 1)
        return Int(clamping: max(whole, 32))
    }
}

#if os(macOS) || os(Linux)
extension CageImagePlan {
    /// Creates the folder owner-only (0700), refuses a folder that is a
    /// symlink, owned by someone else or open to others, and keeps it out
    /// of Time Machine (a sparse image of a build is not worth a backup).
    /// On Linux it holds the copies themselves (`ProjectCopyBoundary`).
    /// Nil when the folder can't be made safe: the launch then fails rather
    /// than fall back to the shared temp folder.
    public static func prepareFolder(configurationDirectory: URL) -> URL? {
        let url = folder(configurationDirectory: configurationDirectory)
        let path = url.path
        // rv's configuration folder normally exists already; make it
        // owner-only if this is the first thing rv writes there. A home
        // with no `.config` yet (a new account, or a test's own HOME) gets
        // that folder first; one rv can't make still fails below.
        let parent = configurationDirectory.deletingLastPathComponent().path
        if access(parent, F_OK) != 0 {
            try? FileManager.default.createDirectory(
                atPath: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        if mkdir(configurationDirectory.path, 0o700) != 0, errno != EEXIST { return nil }
        if mkdir(path, 0o700) != 0, errno != EEXIST { return nil }
        var status = stat()
        guard lstat(path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR, status.st_uid == geteuid() else {
            return nil
        }
        if status.st_mode & 0o077 != 0, chmod(path, 0o700) != 0 { return nil }
        #if os(macOS)
        var excluded = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)
        #endif
        return url
    }
}
#endif
