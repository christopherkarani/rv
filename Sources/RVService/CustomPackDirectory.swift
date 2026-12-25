#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVEngine
import RVPacks
import RVPolicy

/// The owner's custom packs on disk: `~/.config/rv/packs/*.json` (G5).
///
/// The folder is rv's own config, so the secret-path rule already stops an
/// agent's command or file tool from writing (or reading) it. This reader
/// adds what a path rule cannot: it reads only regular files (a symlink
/// could point somewhere an agent can write), owned by this account and
/// not writable by group or others, and of bounded size. Anything else is
/// refused with a one-line reason, for that file only.
///
/// Every door scans the folder on each evaluate. A file whose stat is
/// unchanged is not read or validated again (`cache`), so the steady cost
/// is one `readdir` and one `lstat` per file. No folder costs one `lstat`.
package enum CustomPackDirectory {
    /// `~/.config/rv/packs`.
    package static func url(home: HomeDirectory) -> URL {
        RVPolicyPaths.configDirectory(home: home).appendingPathComponent("packs", isDirectory: true)
    }

    /// The file `rv packs new <name>` writes.
    package static func fileURL(home: HomeDirectory, stem: String) -> URL {
        url(home: home).appendingPathComponent(stem + ".json", isDirectory: false)
    }

    /// The custom packs under `home`, against the bundled `index`.
    package static func scan(home: HomeDirectory, builtIn index: PackIndex) -> CustomPackScan {
        let folder = url(home: home)
        var info = stat()
        // unsafe: lstat gets String arguments as C strings that live for the call; `&` passes pointers to
        // locals (`info`) that outlive the call.
        guard unsafe lstat(folder.path, &info) == 0 else {
            return remembering(errno == ENOENT ? .empty : .folderRefused("rv cannot read \(folder.path)"), folder: folder.path, read: [])
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            return remembering(.folderRefused("\(folder.path) is not a folder"), folder: folder.path, read: [])
        }
        // A folder others can change refuses every file in it, but each file
        // is still named (with its keywords, so an enabled one fails closed).
        let folderProblem = ownershipProblem(info, what: "the packs folder")
        let listed: [String]
        do {
            listed = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        } catch {
            return remembering(.folderRefused("rv cannot read \(folder.path)"), folder: folder.path, read: [])
        }
        let names = listed
            .filter { $0.hasSuffix(".json") && $0.hasPrefix(".") == false }
            .sorted()
        var stamps: [CustomPackScan.Stamp] = [CustomPackScan.Stamp(name: "", info)]
        var results: [(fileName: String, result: Result<PackDocument, CustomPackProblem>)] = []
        let read = Array(names.prefix(maxFiles))
        for name in read {
            let path = folder.appendingPathComponent(name).path
            let (stamp, result) = loadFile(name: name, path: path, index: index, folderProblem: folderProblem)
            stamps.append(stamp)
            results.append((name, result))
        }
        return remembering(
            CustomPackScan(stamps: stamps, set: CustomPackSet(results: results)), folder: folder.path, read: read, all: names)
    }

    /// Files read per scan; names past it are not opened.
    private static let maxFiles = CustomPackLimits.maxPacks * 4

    /// Validated results by path, reused while the file's stat is the same.
    private static let cache = Locked<[String: (CustomPackScan.Stamp, Result<PackDocument, CustomPackProblem>)]>([:])

    /// Recovered keywords by path while the folder itself is refused, so a
    /// group-writable folder does not re-read every file on every evaluate.
    private static let folderRefusedKeywords = Locked<[String: (CustomPackScan.Stamp, [String])]>([:])

    /// The keywords each pack last loaded with, for this process. A pack
    /// that later fails without readable keywords (a syntax error, over
    /// 64 KB, a symlink, past the file cap, or gone) still stands in with
    /// these, so an enabled one keeps stopping its commands. Keyed by the
    /// packs folder, then the pack id.
    private static let lastGoodKeywords = Locked<[String: [PackID: [String]]]>([:])

    /// Records what loaded and fills in remembered keywords for what did
    /// not: a refusal with none, a file past `maxFiles`, or a file gone.
    private static func remembering(
        _ scan: CustomPackScan, folder: String, read: [String], all: [String] = []
    ) -> CustomPackScan {
        let remembered = lastGoodKeywords.withLock { all -> [PackID: [String]] in
            var memory = all[folder] ?? [:]
            for document in scan.set.loaded where memory[document.id] != nil || memory.count < maxFiles {
                memory[document.id] = document.keywords
            }
            if memory.isEmpty == false { all[folder] = memory }
            return memory
        }
        guard remembered.isEmpty == false else { return scan }
        var refused = scan.set.refused.map { problem -> CustomPackProblem in
            guard problem.keywords.isEmpty, let id = problem.packID, let keywords = remembered[id] else { return problem }
            var filled = problem
            filled.keywords = keywords
            return filled
        }
        let seen = Set(scan.set.loaded.map(\.id)).union(refused.compactMap(\.packID))
        let readNames = Set(read), allNames = Set(all)
        // No file was looked at: the folder's own problem is why.
        let folderProblem = scan.set.refused.first { $0.packID == nil && $0.fileName == CustomPackScan.folderName }?.why
        for (id, keywords) in remembered.sorted(by: { $0.key.rawValue < $1.key.rawValue }) where seen.contains(id) == false {
            let fileName = String(id.rawValue.dropFirst(CustomPack.namespace.count + 1)) + ".json"
            guard readNames.contains(fileName) == false else { continue }
            let why = allNames.contains(fileName)
                ? "rv reads at most \(maxFiles) files in the packs folder"
                : folderProblem ?? "the file is gone (it loaded earlier)"
            refused.append(CustomPackProblem(fileName: fileName, packID: id, why: why, keywords: keywords))
        }
        return CustomPackScan(stamps: scan.stamps, set: CustomPackSet(loaded: scan.set.loaded, refused: refused))
    }

    private static func loadFile(
        name: String, path: String, index: PackIndex, folderProblem: String?
    ) -> (CustomPackScan.Stamp, Result<PackDocument, CustomPackProblem>) {
        var info = stat()
        let stem = String(name.dropLast(5))
        // A refused regular file's keywords, read without following links:
        // only ever used to keep an enabled pack stopping its commands.
        func keywords() -> [String] {
            guard (info.st_mode & S_IFMT) == S_IFREG else { return [] }
            return readBounded(path, followLinks: false).map(CustomPack.recoverKeywords) ?? []
        }
        func refused(_ why: String, keywords: [String] = []) -> Result<PackDocument, CustomPackProblem> {
            .failure(CustomPackProblem(fileName: name, packID: CustomPack.packID(stem: stem), why: why, keywords: keywords))
        }
        // unsafe: lstat gets String arguments as C strings that live for the call; `&` passes pointers to
        // locals (`info`) that outlive the call.
        guard unsafe lstat(path, &info) == 0 else {
            return (CustomPackScan.Stamp(name: name), refused("rv cannot read it"))
        }
        let stamp = CustomPackScan.Stamp(name: name, info)
        if let folderProblem {
            if let cached = folderRefusedKeywords.withLock({ $0[path] }), cached.0 == stamp {
                return (stamp, refused(folderProblem, keywords: cached.1))
            }
            let recovered = keywords()
            folderRefusedKeywords.withLock { $0[path] = (stamp, recovered) }
            return (stamp, refused(folderProblem, keywords: recovered))
        }
        if let cached = cache.withLock({ $0[path] }), cached.0 == stamp { return (stamp, cached.1) }
        let result: Result<PackDocument, CustomPackProblem>
        if (info.st_mode & S_IFMT) != S_IFREG {
            result = refused("not a regular file (rv does not follow links here)")
        } else if let why = ownershipProblem(info, what: "it") {
            result = refused(why, keywords: keywords())
        } else if Int(info.st_size) > CustomPackLimits.maxFileBytes {
            result = refused("the file is over \(CustomPackLimits.maxFileBytes / 1024) KB")
        } else if let data = readBounded(path, followLinks: false) {
            result = CustomPack.load(fileName: name, data: data, builtIn: index, patternProblem: patternProblem)
        } else {
            result = refused("rv cannot read it")
        }
        cache.withLock { $0[path] = (stamp, result) }
        return (stamp, result)
    }

    /// The engine's own compile: a pattern the engine cannot compile would
    /// be quarantined at evaluate and silently stop nothing.
    package static func patternProblem(_ pattern: String) -> String? {
        do {
            _ = try ICUPatternEngine().compile(pattern)
            return nil
        } catch {
            return "not a valid ICU regular expression"
        }
    }

    private static func ownershipProblem(_ info: stat, what: String) -> String? {
        if info.st_uid != getuid() { return "\(what) is owned by another account" }
        if (info.st_mode & mode_t(S_IWGRP | S_IWOTH)) != 0 {
            return "other accounts can change \(what) (chmod go-w)"
        }
        return nil
    }

    /// A regular file of at most `CustomPackLimits.maxFileBytes`, or nil.
    /// `O_NONBLOCK`, so a FIFO fails at once instead of hanging a door.
    package static func readBounded(_ path: String, followLinks: Bool) -> Data? {
        // unsafe: open gets String arguments as C strings that live for the call; `&` passes pointers to
        // locals (`info`) that outlive the call; buffer pointers are used only inside their closure, with the
        // buffer's own count.
        let fd = unsafe open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | (followLinks ? 0 : O_NOFOLLOW))
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard unsafe fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              Int(info.st_size) <= CustomPackLimits.maxFileBytes
        else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { unsafe read(fd, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
            guard data.count <= CustomPackLimits.maxFileBytes else { return nil }
        }
    }
}

/// One scan of the packs folder: what loaded, what was refused, and the
/// stat of each file, so a door can tell when the folder changed.
package struct CustomPackScan: Equatable, Sendable {
    package struct Stamp: Equatable, Sendable {
        var name: String
        var device: UInt64 = 0
        var inode: UInt64 = 0
        var size: Int64 = 0
        var mode: UInt32 = 0
        var modifiedSeconds: Int = 0
        var modifiedNanoseconds: Int = 0
        var changedSeconds: Int = 0
        var changedNanoseconds: Int = 0

        init(name: String) {
            self.name = name
        }

        init(name: String, _ info: stat) {
            self.name = name
            device = UInt64(info.st_dev)
            inode = UInt64(info.st_ino)
            size = Int64(info.st_size)
            mode = UInt32(info.st_mode)
            #if canImport(Darwin)
            modifiedSeconds = Int(info.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int(info.st_mtimespec.tv_nsec)
            changedSeconds = Int(info.st_ctimespec.tv_sec)
            changedNanoseconds = Int(info.st_ctimespec.tv_nsec)
            #else
            modifiedSeconds = Int(info.st_mtim.tv_sec)
            modifiedNanoseconds = Int(info.st_mtim.tv_nsec)
            changedSeconds = Int(info.st_ctim.tv_sec)
            changedNanoseconds = Int(info.st_ctim.tv_nsec)
            #endif
        }
    }

    package var stamps: [Stamp]
    package var set: CustomPackSet

    package static let empty = CustomPackScan(stamps: [], set: .empty)

    /// Stands in for a file name when the folder itself is refused.
    static let folderName = "packs"

    static func folderRefused(_ why: String) -> CustomPackScan {
        CustomPackScan(stamps: [Stamp(name: "\u{0}folder:" + why)], set: CustomPackSet(refused: [
            CustomPackProblem(fileName: folderName, packID: nil, why: why),
        ]))
    }
}

/// The pack library every door and command reads: the bundled index plus
/// the owner's custom packs for `home` (none for a nil home).
package enum PackLibraries {
    package static func current(home: HomeDirectory?) throws -> PackLibrary {
        let index = try builtInIndex()
        guard let home else { return PackLibrary(builtInIndex: index, custom: .empty) }
        var custom = CustomPackDirectory.scan(home: home, builtIn: index).set
        if let folder = custom.refused.first(where: { $0.fileName == CustomPackScan.folderName }) {
            custom = CustomPackSet(loaded: custom.loaded, refused: custom.refused + unread(home: home, custom, folder: folder))
        }
        return PackLibrary(builtInIndex: index, custom: custom)
    }

    /// The custom packs `[packs]` names while the folder itself is refused:
    /// each is refused for the folder's reason, not reported as a name that
    /// does not exist.
    private static func unread(
        home: HomeDirectory, _ custom: CustomPackSet, folder: CustomPackProblem
    ) -> [CustomPackProblem] {
        // swallow: a `[packs]` rv cannot read is its own problem, reported where it is read
        guard let config = try? PacksConfigStore.load(home: home) else { return [] }
        let known = custom.loaded.map(\.id) + custom.refused.compactMap(\.packID)
        return Set(config.enabled + config.disabled).sorted().compactMap { name in
            guard let id = PackID(validating: name), let stem = CustomPack.stem(of: id), known.contains(id) == false
            else { return nil }
            return CustomPackProblem(fileName: stem + ".json", packID: id, why: folder.why)
        }
    }

    /// The bundled index, decoded once per process (the bundle is
    /// read-only while the process runs). A failed load is not kept.
    package static func builtInIndex() throws -> PackIndex {
        if let cached = indexCache.withLock({ $0 }) { return cached }
        let index = try PackRegistry.loadIndex()
        indexCache.withLock { $0 = index }
        return index
    }

    private static let indexCache = Locked<PackIndex?>(nil)

    /// The custom packs folder for a door, or nil with no home or no index.
    package static func scan(home: HomeDirectory?) -> CustomPackScan {
        guard let home, let index = try? builtInIndex() else { return .empty }
        return CustomPackDirectory.scan(home: home, builtIn: index)
    }

    /// What a scan compiles: its loaded packs and the stand-ins for the
    /// refused ones (`PackLibrary.failClosedDocuments`).
    package static func customSnapshots(of scan: CustomPackScan) -> [PackSnapshot] {
        guard let index = try? builtInIndex() else { return [] }
        return PackLibrary(builtInIndex: index, custom: scan.set).customSnapshots
    }

    /// Custom snapshots for an evaluate session; empty when the bundled
    /// index cannot be read (the session then has no core packs anyway).
    package static func customSnapshots(home: HomeDirectory?) -> [PackSnapshot] {
        (try? current(home: home))?.customSnapshots ?? []
    }
}
