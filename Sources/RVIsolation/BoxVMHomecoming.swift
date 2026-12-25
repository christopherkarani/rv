#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVFileStore
import RVIsolationCore

/// Homecoming from the box VM (plan 1.8 with 2.x). The agent edits the
/// project copy on the VM's own disk; when an agent session ends the
/// holder leaves that tree as a tar beside the VM's disks
/// (``BoxProjectExport``), and rv brings it into the workspace's private
/// copy, the box volume, never the real folder. From there the review,
/// publish and unmask run as they do for the cage.
///
/// Only what the agent changed comes home. rv keeps a baseline of the
/// guest tree (kind, mode, size, mtime of each name) from the first copy
/// and from each homecoming: a name that still matches it is left alone in
/// the box volume, so a file you changed on the Mac since the VM's copy
/// was made is not turned back. A name gone from the guest since the
/// baseline is removed. Without a baseline nothing is removed.
///
/// The archive comes from the VM and is read as untrusted: every name is
/// relative with no `.` or `..` part, links are made as links and never
/// followed (each folder is reached one name at a time, `O_NOFOLLOW`),
/// modes keep only the permission bits, the box-only build folders and
/// `.git/worktrees` are never written or removed, and the whole archive is
/// read before anything is written.
enum BoxVMHomecoming {
    /// One name's state, as the archive and the baseline record it.
    struct Stamp: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable {
            case file = "f", directory = "d", symlink = "l"
        }

        var kind: Kind
        var mode: UInt16
        var size: UInt64
        /// Whole seconds (what a GNU tar header keeps).
        var mtime: Int64
        var target: String?
        /// The file's SHA-256, kept where size and mtime can't tell an edit:
        /// one of the same length within the same second
        /// (``BoxVMHomecoming/recentSeconds``).
        var digest: String?

        /// Folders change mtime whenever a name inside them does: only
        /// their kind and mode count. A symlink is its target: its mode is
        /// 0777 in a tar and 0755 on a Mac, and means nothing on either.
        func matches(_ other: Stamp) -> Bool {
            if kind == .symlink, other.kind == .symlink { return target == other.target }
            guard kind == other.kind, mode == other.mode else { return false }
            if kind == .directory { return true }
            return size == other.size && mtime == other.mtime && target == other.target
        }
    }

    /// One archive member.
    struct Member: Equatable, Sendable {
        var path: String
        var stamp: Stamp
        /// Where a file's bytes start in the archive.
        var offset: UInt64
    }

    enum Failure: Error, Equatable, Sendable, CustomStringConvertible {
        /// `"\(error)"` prints `message`, never the case name.
        var description: String { message }

        case unreadable
        case malformed(String)
        case unsafeName(String)
        case tooLarge
        case notWritten(String)

        var message: String {
            switch self {
            case .unreadable: "the box's tree could not be read"
            case .malformed(let why): "the box's tree is not a whole archive (\(why))"
            case .unsafeName(let name): "the box's tree names \(Self.shown(name)), which can't come home"
            case .tooLarge: "the box's tree has more names than the review reads"
            case .notWritten(let path): "\(Self.shown(path)) could not be written into the box copy"
            }
        }

        /// A name from the VM, printable: control characters escaped, long ones cut.
        static func shown(_ name: String) -> String {
            let escaped = name.unicodeScalars.map { $0.value < 0x20 || $0.value == 0x7f ? "?" : String($0) }.joined()
            return "\"" + (escaped.count > 200 ? String(escaped.prefix(200)) + "..." : escaped) + "\""
        }
    }

    /// What one homecoming does to the box volume.
    struct Plan: Equatable, Sendable {
        var writes: [Member] = []
        /// Deepest first.
        var removals: [String] = []
    }

    // MARK: Pure

    /// Names never brought home or removed: the box-only build folders and
    /// caches no box copy holds (``BoxGuestPlan/copySkippedFolders``) at
    /// any depth, git's per-checkout worktree records, and rv's own seat
    /// refs and their logs (``BoxGuestPlan/seatRefFolders``; their lines
    /// in `.git/packed-refs` are dropped as it comes home).
    static func isExcluded(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        if parts.contains(where: { BoxGuestPlan.skipsInCopy(String($0)) }) { return true }
        if BoxGuestPlan.isSeatRefPath(path) { return true }
        return path == ".git/worktrees" || path.hasPrefix(".git/worktrees/")
    }

    /// The one file that comes home rewritten: rv's seat refs leave it.
    static let packedRefs = ".git/packed-refs"
    /// The largest `.git/packed-refs` rewritten on the way home.
    static let maximumPackedRefsBytes: UInt64 = 64 << 20

    /// `members` against `baseline`: names that differ from it are written,
    /// names it has that the archive lacks are removed. `sameContent` says
    /// whether a file's bytes in the archive have the digest its record has.
    static func plan(
        _ members: [Member], baseline: [String: Stamp]?, sameContent: (Member, String) -> Bool = { _, _ in true }
    ) -> Plan {
        var plan = Plan()
        var present = Set<String>()
        for member in members where isExcluded(member.path) == false {
            present.insert(member.path)
            if let before = baseline?[member.path], before.matches(member.stamp),
                before.digest.map({ sameContent(member, $0) }) ?? true { continue }
            plan.writes.append(member)
        }
        if let baseline {
            plan.removals = baseline.keys.filter { present.contains($0) == false && isExcluded($0) == false }
                .sorted { lhs, rhs in
                    let left = lhs.split(separator: "/").count
                    let right = rhs.split(separator: "/").count
                    return left == right ? lhs > rhs : left > right
                }
        }
        // Folders first, shallowest first, so files land in them.
        plan.writes.sort { lhs, rhs in
            if (lhs.stamp.kind == .directory) != (rhs.stamp.kind == .directory) { return lhs.stamp.kind == .directory }
            return lhs.path.split(separator: "/").count < rhs.path.split(separator: "/").count
        }
        return plan
    }

    /// A member name as a tree-relative path: `./` dropped, a trailing `/`
    /// dropped. Nil for the root itself; a failure for anything absolute
    /// or with an empty, `.` or `..` part.
    static func relativeName(_ raw: String) -> Result<String?, Failure> {
        var name = Substring(raw)
        while name.hasPrefix("./") { name = name.dropFirst(2) }
        while name.hasSuffix("/") { name = name.dropLast() }
        if name.isEmpty || name == "." { return .success(nil) }
        guard name.hasPrefix("/") == false, let parts = BoxPath.parts(String(name)), parts.isEmpty == false else {
            return .failure(.unsafeName(raw))
        }
        return .success(parts.joined(separator: "/"))
    }

    // MARK: The archive (GNU tar)

    /// Every member of the GNU tar at `descriptor`. The archive must end
    /// with its end-of-archive block; a short or damaged one is refused.
    static func members(descriptor: Int32, maximumMembers: Int = BoxHomecomingScan.maxEntries) -> Result<[Member], Failure> {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return .failure(.unreadable) }
        let length = UInt64(info.st_size)
        var members: [Member] = []
        var offset: UInt64 = 0
        var longName: String?
        var longLink: String?
        while true {
            guard offset + 512 <= length else { return .failure(.malformed("it ends early")) }
            guard let block = readBlock(descriptor, at: offset, count: 512) else { return .failure(.unreadable) }
            if block.allSatisfy({ $0 == 0 }) { return .success(members) }
            guard checksumMatches(block) else { return .failure(.malformed("a header checksum is wrong")) }
            guard let size = number(block[124..<136]), let mtime = time(block[136..<148]),
                let mode = number(block[100..<108])
            else { return .failure(.malformed("a header number is unreadable")) }
            let dataStart = offset + 512
            // Before the rounding, which a made-up size would overflow.
            guard size <= length - dataStart else { return .failure(.malformed("a member ends early")) }
            let padded = (size + 511) / 512 * 512
            guard dataStart + padded <= length else { return .failure(.malformed("a member ends early")) }
            offset = dataStart + padded
            let type = block[156]
            switch type {
            case UInt8(ascii: "L"), UInt8(ascii: "K"):
                guard size <= 65_536, let data = readBlock(descriptor, at: dataStart, count: Int(size)) else {
                    return .failure(.malformed("a long name is too long"))
                }
                let text = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
                if type == UInt8(ascii: "L") { longName = text } else { longLink = text }
                continue
            default:
                break
            }
            let rawName = longName ?? cString(block[0..<100])
            let rawLink = longLink ?? cString(block[157..<257])
            longName = nil
            longLink = nil
            let kind: Stamp.Kind
            switch type {
            case UInt8(ascii: "0"), 0, UInt8(ascii: "7"): kind = .file
            case UInt8(ascii: "5"): kind = .directory
            case UInt8(ascii: "2"): kind = .symlink
            case UInt8(ascii: "3"), UInt8(ascii: "4"), UInt8(ascii: "6"): continue  // devices, FIFOs: never come home
            default: return .failure(.malformed("member type \(Character(UnicodeScalar(type))) is not read"))
            }
            let path: String
            switch relativeName(rawName) {
            case .failure(let failure): return .failure(failure)
            case .success(nil): continue
            case .success(let name?): path = name
            }
            if kind == .symlink, rawLink.isEmpty || rawLink.contains("\0") { return .failure(.unsafeName(rawName)) }
            members.append(Member(
                path: path,
                stamp: Stamp(
                    kind: kind, mode: UInt16(truncatingIfNeeded: mode) & 0o777, size: kind == .file ? size : 0,
                    mtime: mtime, target: kind == .symlink ? rawLink : nil),
                offset: dataStart))
            guard members.count <= maximumMembers else { return .failure(.tooLarge) }
        }
    }

    static func readBlock(_ descriptor: Int32, at offset: UInt64, count: Int) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: count)
        var done = 0
        while done < count {
            let got = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return pread(descriptor, base + done, count - done, off_t(offset) + off_t(done))
            }
            if got < 0, errno == EINTR { continue }
            guard got > 0 else { return nil }
            done += got
        }
        return buffer
    }

    private static func cString(_ bytes: ArraySlice<UInt8>) -> String {
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    /// An octal field, or GNU base-256 (high bit set).
    static func number(_ field: ArraySlice<UInt8>) -> UInt64? {
        guard let first = field.first else { return nil }
        if first & 0x80 != 0 {
            var value: UInt64 = UInt64(first & 0x7f)
            for byte in field.dropFirst() {
                guard value >> 56 == 0 else { return nil }
                value = value << 8 | UInt64(byte)
            }
            return value
        }
        var value: UInt64 = 0
        var seen = false
        for byte in field {
            if byte == 0 || byte == 32 {
                if seen { break } else { continue }
            }
            guard byte >= 48, byte <= 55, value >> 60 == 0 else { return nil }
            value = value * 8 + UInt64(byte - 48)
            seen = true
        }
        return value
    }

    /// A time field: ``number(_:)``, or before 1970 GNU's negative base-256
    /// (two's complement, first byte 0xff).
    static func time(_ field: ArraySlice<UInt8>) -> Int64? {
        guard field.first == 0xff else { return number(field).map(Int64.init(clamping:)) }
        var value: Int64 = -1
        for byte in field.dropFirst() {
            guard value >= Int64.min >> 8 else { return nil }
            value = value << 8 | Int64(byte)
        }
        return value
    }

    private static func checksumMatches(_ block: [UInt8]) -> Bool {
        guard let stored = number(block[148..<156]) else { return false }
        var sum: UInt64 = 0
        for (index, byte) in block.enumerated() { sum += (148..<156).contains(index) ? 32 : UInt64(byte) }
        return sum == stored
    }

    // MARK: Baselines

    static func readBaseline(_ path: String) -> [String: Stamp]? {
        guard let data = BoxFileRead.contents(path, limit: 512 << 20) else { return nil }
        return try? JSONDecoder().decode([String: Stamp].self, from: data)
    }

    static func writeBaseline(_ baseline: [String: Stamp], to path: String) -> Bool {
        guard let data = try? JSONEncoder().encode(baseline) else { return false }
        let temporary = path + ".\(getpid()).\(UUID().uuidString).new"
        guard let file = OwnedDescriptor(open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600))
        else { return false }
        var ok = writeAll(file.raw, data)
        if file.close() == false { ok = false }
        guard ok, rename(temporary, path) == 0 else {
            unlink(temporary)
            return false
        }
        return true
    }

    /// The baseline of a tree on the host: what the VM's first copy of it
    /// holds (the guest copies with mode and mtime kept). Never through a
    /// link; nil when a folder can't be listed or the tree is too large.
    static func stamps(of root: String) -> [String: Stamp]? {
        let recent = Int64(Date().timeIntervalSince1970) - recentSeconds
        var found: [String: Stamp] = [:]
        var pending = [""]
        while let relative = pending.popLast() {
            let directory = relative.isEmpty ? root : root + "/" + relative
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else { return nil }
            for name in names {
                let child = relative.isEmpty ? name : relative + "/" + name
                guard isExcluded(child) == false, var stamp = stamp(at: root + "/" + child) else { continue }
                if stamp.kind == .file, stamp.mtime >= recent { stamp.digest = digest(ofFile: root + "/" + child) }
                found[child] = stamp
                guard found.count <= BoxHomecomingScan.maxEntries else { return nil }
                if stamp.kind == .directory { pending.append(child) }
            }
        }
        return found
    }

    static func stamp(at path: String) -> Stamp? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
        let mtime = Int64(info.st_mtimespec.tv_sec)
        #else
        let mtime = Int64(info.st_mtim.tv_sec)
        #endif
        let mode = UInt16(info.st_mode & 0o777)
        switch info.st_mode & S_IFMT {
        case S_IFREG: return Stamp(kind: .file, mode: mode, size: UInt64(info.st_size), mtime: mtime)
        case S_IFDIR: return Stamp(kind: .directory, mode: mode, size: 0, mtime: mtime)
        case S_IFLNK:
            guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return nil }
            return Stamp(kind: .symlink, mode: mode, size: 0, mtime: mtime, target: target)
        default: return nil
        }
    }

    // MARK: I/O

    /// The layout of `workspace`'s box VM under rv's config directory.
    static func layout(configDirectory: URL, workspace: String) -> BoxProjectVMLayout? {
        guard let id = BoxProjectIdentity.id(forCanonicalProject: workspace) else { return nil }
        let root = configDirectory.appendingPathComponent("microvm", isDirectory: true).path
        return BoxProjectVMLayout(stateRoot: root, project: id)
    }

    /// Whether the VM's record says its first copy is made and its project
    /// disk is there (``BoxVMRecord/skipsSeed(projectDiskExists:)``).
    static func isSeeded(layout: BoxProjectVMLayout) -> Bool {
        guard let data = BoxFileRead.contents(layout.stateFile, limit: 1 << 20),
            let record = try? JSONDecoder().decode(BoxVMRecord.self, from: data)
        else { return false }
        return record.skipsSeed(projectDiskExists: access(layout.projectDisk, F_OK) == 0)
    }

    /// Before the VM's first copy of the project (a boot that seeds): the
    /// box volume it copies is the baseline, replacing any older one.
    static func recordFirstCopy(layout: BoxProjectVMLayout, boxRoot: String) {
        guard let baseline = stamps(of: boxRoot),
            // A project's first box: nothing has made its VM's folder yet.
            (try? FileManager.default.createDirectory(
                atPath: layout.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil,
            ensurePrivateFolder(layout.homecoming)
        else { return }
        _ = writeBaseline(baseline, to: layout.homecomingBaseline)
    }

    /// Before a launch of an already copied VM: the box volume as the
    /// launch found it, for the holder to make the baseline if this launch
    /// boots (and so refreshes) the VM
    /// (``BoxProjectVMLayout/homecomingNextBaseline``). Names the refresh
    /// brought in then match the baseline and never come home as the
    /// agent's. When the volume can't be read, no older record is left to
    /// be taken for it.
    static func recordNextBaseline(layout: BoxProjectVMLayout, boxRoot: String) {
        guard let baseline = stamps(of: boxRoot), ensurePrivateFolder(layout.homecoming),
            writeBaseline(baseline, to: layout.homecomingNextBaseline)
        else {
            unlink(layout.homecomingNextBaseline)
            return
        }
    }

    /// Brings the archive the holder left (if any) into `boxRoot`. Nil when
    /// there was none; else the line for the owner. The archive is claimed
    /// first (renamed), so a newer one the holder writes meanwhile waits for
    /// the next homecoming, and one whose rv died is done again. One at a
    /// time: a landing waits for it (``finish(configDirectory:project:boxRoot:)``).
    static func bringHome(layout: BoxProjectVMLayout, boxRoot: String) -> String? {
        guard access(layout.homecoming, F_OK) == 0 else { return nil }
        guard let lock = homeLock(layout) else {
            return "rv could not bring the box's changes home (another rv is at it); they stay in the box"
        }
        defer { lock.release() }
        return bringHomeLocked(layout: layout, boxRoot: boxRoot)
    }

    /// Before a landing reads the box volume: waits out a homecoming under
    /// way, and brings home an archive still waiting. False when another one
    /// does not end; what came home then can't be told. Whether all of it
    /// did is ``BoxHomeProof``'s to say.
    static func finish(configDirectory: URL, project: String, boxRoot: String) -> Bool {
        guard let layout = layout(configDirectory: configDirectory, workspace: project),
            access(layout.homecoming, F_OK) == 0
        else { return true }
        guard let lock = homeLock(layout) else { return false }
        defer { lock.release() }
        _ = bringHomeLocked(layout: layout, boxRoot: boxRoot)
        return true
    }

    private static func homeLock(_ layout: BoxProjectVMLayout) -> BoxLandingLock? {
        BoxLandingLock.acquire(
            in: URL(fileURLWithPath: layout.homecoming, isDirectory: true), named: "home.lock",
            waiting: BoxLanding.lockWait)
    }

    private static func bringHomeLocked(layout: BoxProjectVMLayout, boxRoot: String) -> String? {
        let covered = BoxHomeProof.claimExported(layout: layout)
        defer { BoxHomeProof.dropClaim(layout: layout) }
        let claimed = layout.homecomingClaimed
        // None waits: one may be left from an rv that died before it was all in.
        guard rename(layout.homecomingArchive, claimed) == 0 || access(claimed, F_OK) == 0 else { return nil }
        guard let archive = OwnedDescriptor(open(claimed, O_RDONLY | O_NOFOLLOW | O_CLOEXEC))
        else { return "rv could not bring the box's changes home (" + Failure.unreadable.message + "); they stay in the box" }
        switch apply(archive: archive.raw, boxRoot: boxRoot, baseline: readBaseline(layout.homecomingBaseline)) {
        case .failure(let failure):
            return "rv could not bring all the box's changes home (" + failure.message + ")"
        case .success(let result):
            _ = writeBaseline(result.baseline, to: layout.homecomingBaseline)
            if let covered { BoxHomeProof.cameHome(layout: layout, session: covered) }
            let count = result.plan.writes.count + result.plan.removals.count
            return count == 0 ? nil : "rv brought the box's changes home for review (rv review)"
        }
    }

    /// Reads the whole archive, then makes `boxRoot` hold what the agent
    /// changed. Returns the plan run and the new baseline.
    static func apply(
        archive fd: Int32, boxRoot: String, baseline: [String: Stamp]?
    ) -> Result<(plan: Plan, baseline: [String: Stamp]), Failure> {
        let members: [Member]
        switch Self.members(descriptor: fd) {
        case .failure(let failure): return .failure(failure)
        case .success(let read): members = read
        }
        let plan = plan(members, baseline: baseline) { digest(of: $0, archive: fd) == $1 }
        for member in plan.writes {
            guard place(member, archive: fd, boxRoot: boxRoot) else { return .failure(.notWritten(member.path)) }
        }
        for path in plan.removals {
            guard removeTree(path, boxRoot: boxRoot) else { return .failure(.notWritten(path)) }
        }
        var next: [String: Stamp] = [:]
        for member in members where isExcluded(member.path) == false {
            next[member.path] = member.stamp
            if member.stamp.kind == .file { next[member.path]?.digest = baseline?[member.path]?.digest }
        }
        // The agent wrote these since the last record and may be at them
        // still: the next edit can fall in the same second.
        for member in plan.writes where member.stamp.kind == .file {
            next[member.path]?.digest = digest(of: member, archive: fd)
        }
        return .success((plan, next))
    }

    /// Puts one member at `boxRoot/path`, replacing what is there; a file
    /// with the same bytes and mode is left as it is.
    static func place(_ member: Member, archive: Int32, boxRoot: String) -> Bool {
        let name = BoxPath.name(member.path)
        return BoxFolder.with(BoxPath.parent(member.path), in: boxRoot, making: .private) { folder in
            var info = stat()
            let exists = fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0
            let existingKind = exists ? info.st_mode & S_IFMT : 0
            switch member.stamp.kind {
            case .directory:
                if exists, existingKind != S_IFDIR, removeEntry(name, in: folder) == false { return false }
                if existingKind != S_IFDIR, mkdirat(folder, name, 0o700) != 0 { return false }
                guard let opened = OwnedDescriptor(openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
                else { return false }
                return fchmod(opened.raw, mode_t(member.stamp.mode | 0o700)) == 0
            case .symlink:
                if exists, existingKind == S_IFLNK, readLink(name, in: folder) == member.stamp.target { return true }
                let temporary = BoxHomecomingApply.unfinishedPrefix + UUID().uuidString
                guard let target = member.stamp.target, symlinkat(target, folder, temporary) == 0 else { return false }
                if exists, existingKind == S_IFDIR, removeEntry(name, in: folder) == false {
                    unlinkat(folder, temporary, 0)
                    return false
                }
                guard renameat(folder, temporary, folder, name) == 0 else {
                    unlinkat(folder, temporary, 0)
                    return false
                }
                return true
            case .file where member.path == packedRefs:
                guard member.stamp.size <= maximumPackedRefsBytes,
                    let raw = member.stamp.size == 0 ? [] : readBlock(archive, at: member.offset, count: Int(member.stamp.size))
                else { return false }
                return placeBytes(BoxGuestPlan.packedRefsWithoutSeatRefs(raw), mode: member.stamp.mode, name: name, in: folder)
            case .file:
                if exists, existingKind == S_IFREG, UInt16(info.st_mode & 0o777) == member.stamp.mode,
                    UInt64(info.st_size) == member.stamp.size,
                    sameBytes(name, in: folder, archive: archive, offset: member.offset, size: member.stamp.size)
                {
                    return true
                }
                let temporary = BoxHomecomingApply.unfinishedPrefix + UUID().uuidString
                guard let output = OwnedDescriptor(
                    openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600))
                else { return false }
                var ok = copyRange(archive, offset: member.offset, size: member.stamp.size, to: output.raw)
                if fchmod(output.raw, mode_t(member.stamp.mode)) != 0 { ok = false }
                if output.close() == false { ok = false }
                if ok, exists, existingKind == S_IFDIR, removeEntry(name, in: folder) == false { ok = false }
                guard ok, renameat(folder, temporary, folder, name) == 0 else {
                    unlinkat(folder, temporary, 0)
                    return false
                }
                return true
            }
        }
    }

    /// `bytes` as the file `name` in `folder` (a file with the same bytes
    /// and mode is left as it is), through a temporary name.
    private static func placeBytes(_ bytes: [UInt8], mode: UInt16, name: String, in folder: Int32) -> Bool {
        var info = stat()
        let exists = fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0
        let existingKind = exists ? info.st_mode & S_IFMT : 0
        if exists, existingKind == S_IFREG, UInt16(info.st_mode & 0o777) == mode, UInt64(info.st_size) == UInt64(bytes.count) {
            if let file = OwnedDescriptor(openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)),
                bytes.isEmpty || readBlock(file.raw, at: 0, count: bytes.count) == bytes
            {
                return true
            }
        }
        let temporary = BoxHomecomingApply.unfinishedPrefix + UUID().uuidString
        guard let output = OwnedDescriptor(
            openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600))
        else { return false }
        var ok = writeAll(output.raw, bytes)
        if fchmod(output.raw, mode_t(mode)) != 0 { ok = false }
        if output.close() == false { ok = false }
        if ok, exists, existingKind == S_IFDIR, removeEntry(name, in: folder) == false { ok = false }
        guard ok, renameat(folder, temporary, folder, name) == 0 else {
            unlinkat(folder, temporary, 0)
            return false
        }
        return true
    }

    /// Removes `boxRoot/path` and everything under it; gone already is fine.
    static func removeTree(_ path: String, boxRoot: String) -> Bool {
        BoxFolder.with(BoxPath.parent(path), in: boxRoot, making: .existing, missingIsFine: true) { folder in
            removeEntry(BoxPath.name(path), in: folder)
        }
    }

    /// Removes `name` in `folder`, a folder with everything in it, never
    /// through a link.
    private static func removeEntry(_ name: String, in folder: Int32, depth: Int = 0) -> Bool {
        var info = stat()
        guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
        guard info.st_mode & S_IFMT == S_IFDIR else { return unlinkat(folder, name, 0) == 0 }
        guard depth < 256 else { return false }
        guard let child = OwnedDescriptor(openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)),
            let copy = OwnedDescriptor(duplicating: child.raw), let listing = fdopendir(copy.raw)
        else { return false }
        // `closedir` closes it.
        _ = copy.release()
        var names: [String] = []
        while let entry = readdir(listing) {
            let entryName = withUnsafeBytes(of: entry.pointee.d_name) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            if entryName != ".", entryName != ".." { names.append(entryName) }
        }
        closedir(listing)
        var ok = true
        for entryName in names where removeEntry(entryName, in: child.raw, depth: depth + 1) == false { ok = false }
        return ok && unlinkat(folder, name, AT_REMOVEDIR) == 0
    }

    private static func readLink(_ name: String, in folder: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = readlinkat(folder, name, &buffer, buffer.count)
        guard count >= 0, count < buffer.count else { return nil }
        return String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func copyRange(_ source: Int32, offset: UInt64, size: UInt64, to output: Int32) -> Bool {
        var done: UInt64 = 0
        var buffer = ContiguousArray<UInt8>(repeating: 0, count: 1 << 16)
        while done < size {
            let want = Int(min(UInt64(buffer.count), size - done))
            let got = buffer.withUnsafeMutableBytes { pread(source, $0.baseAddress, want, off_t(offset + done)) }
            if got < 0, errno == EINTR { continue }
            guard got > 0 else { return false }
            guard writeAll(output, buffer.span.bytes.extracting(first: got)) else { return false }
            done += UInt64(got)
        }
        return true
    }

    private static func sameBytes(_ name: String, in folder: Int32, archive: Int32, offset: UInt64, size: UInt64) -> Bool {
        guard let file = OwnedDescriptor(openat(folder, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)) else { return false }
        var done: UInt64 = 0
        let chunk = 1 << 16
        while done < size {
            let want = Int(min(UInt64(chunk), size - done))
            guard let left = readBlock(file.raw, at: done, count: want),
                let right = readBlock(archive, at: offset + done, count: want), left == right
            else { return false }
            done += UInt64(want)
        }
        return true
    }

    /// Leaves ``BoxProjectVMLayout/homecomingLanded`` for `project`'s box
    /// once a landing closed it, so its next boot records the box's tree
    /// as what the Mac gave (``BoxLandedSettle``). Only when all the agents
    /// did there came home (``BoxHomeProof``). False when it is not left.
    @discardableResult
    package static func markLanded(configDirectory: URL, project: String) -> Bool {
        guard let layout = layout(configDirectory: configDirectory, workspace: project),
            ensurePrivateFolder(layout.homecoming), let session = BoxHomeProof.home(layout: layout)
        else { return false }
        return BoxHomeProof.write(session, to: layout.homecomingLanded)
    }

    /// Whether an agent's work in `project`'s box is not known to be home.
    static func isOutstanding(configDirectory: URL, project: String) -> Bool {
        layout(configDirectory: configDirectory, workspace: project).map(BoxHomeProof.isOutstanding) ?? false
    }

    private static func ensurePrivateFolder(_ path: String) -> Bool {
        if mkdir(path, 0o700) != 0, errno != EEXIST { return false }
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid()
    }
}
