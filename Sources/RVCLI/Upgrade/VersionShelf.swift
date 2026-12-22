#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// The versions an upgrade replaced, kept side by side (bold pass B8) in
/// `~/.local/bin/.rv-versions/<version>/`, each flat like an install stage:
/// rv's binaries, its packs bundle, its Swift libraries and RVApprovals.app.
/// install.sh shelves the version it replaced once the new one proved
/// itself; `rv upgrade --undo` puts the newest older one back and shelves
/// the one it leaves. The two newest stay.
struct VersionShelf {
    var bin: URL
    var applications: URL
    var files: FileManager = .default

    static let directoryName = ".rv-versions"
    static let keep = 2
    static let approvalsApp = "RVApprovals.app"

    var root: URL { bin.appendingPathComponent(Self.directoryName, isDirectory: true) }

    init(home: String, files: FileManager = .default) {
        bin = URL(fileURLWithPath: home).appendingPathComponent(".local/bin", isDirectory: true)
        applications = URL(fileURLWithPath: home).appendingPathComponent("Applications", isDirectory: true)
        self.files = files
    }

    struct Kept: Equatable, Sendable {
        var version: String
        /// When it went onto the shelf.
        var since: Date
    }

    /// A version as install.sh names a folder: never a path, never hidden.
    static func isVersionName(_ name: String) -> Bool {
        guard (1...32).contains(name.count), name.first?.isNumber == true else { return false }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".+-".contains($0)) }
    }

    /// `0.4.1` before `0.4.0`: numeric parts first, then the text.
    static func isNewer(_ a: String, than b: String) -> Bool {
        func parts(_ v: String) -> [Int] {
            v.split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "+" }).map { Int($0) ?? -1 }
        }
        let (x, y) = (parts(a), parts(b))
        for index in 0..<max(x.count, y.count) {
            let (l, r) = (index < x.count ? x[index] : 0, index < y.count ? y[index] : 0)
            if l != r { return l > r }
        }
        return a > b
    }

    /// The kept versions, newest version first. Unreadable entries are left out.
    func kept() -> [Kept] {
        guard let names = try? files.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.filter(Self.isVersionName).compactMap { name -> Kept? in
            let path = root.appendingPathComponent(name).path
            var directory: ObjCBool = false
            guard files.fileExists(atPath: path, isDirectory: &directory), directory.boolValue,
                  files.isExecutableFile(atPath: path + "/rv"), files.isExecutableFile(atPath: path + "/rvd")
            else { return nil }
            let since = (try? files.attributesOfItem(atPath: path)[.modificationDate] as? Date) ?? .distantPast
            return Kept(version: name, since: since)
        }.sorted { Self.isNewer($0.version, than: $1.version) }
    }

    /// The version `--undo` goes back to: the newest one older than `current`.
    func previous(before current: String) -> Kept? {
        kept().first { Self.isNewer(current, than: $0.version) }
    }

    /// The version a bare `rv upgrade` goes forward to, if one is kept.
    func next(after current: String) -> Kept? {
        kept().first { Self.isNewer($0.version, than: current) }
    }

    // MARK: Moving versions

    /// What of a version sits in the bin dir: the manifest's files, its
    /// packs bundles, and the Swift libraries it recorded.
    func binParts(in directory: URL) -> [String] {
        let libraries = InstallManifest.recordedLibraries(binDirectory: directory.path, fileManager: files)
        let names = InstallManifest.binFiles + ["rv_RVPacks.bundle", "rv_RVPacks.resources", InstallManifest.swiftLibsListName]
            + libraries
        return names.filter { files.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }

    /// Copies the version in the bin dir onto the shelf as `version`,
    /// replacing a kept copy of the same name. The bin dir is untouched.
    func shelve(current version: String) throws {
        guard Self.isVersionName(version) else { throw ShelfError("not a version: \(version)") }
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent(".\(version).installing", isDirectory: true)
        try? files.removeItem(at: staging)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        for name in binParts(in: bin) {
            try files.copyItem(at: bin.appendingPathComponent(name), to: staging.appendingPathComponent(name))
        }
        let app = applications.appendingPathComponent(Self.approvalsApp)
        if files.fileExists(atPath: app.path) {
            try files.copyItem(at: app, to: staging.appendingPathComponent(Self.approvalsApp))
        }
        let shelf = root.appendingPathComponent(version, isDirectory: true)
        try? files.removeItem(at: shelf)
        try files.moveItem(at: staging, to: shelf)
    }

    /// Puts the kept `version` in the bin dir with install.sh's care: each
    /// part copied beside its place and renamed over it, rvd last; parts the
    /// version leaving has and this one lacks go. The shelf copy stays until
    /// `drop`, so a failed switch can go back.
    func place(_ version: String) throws {
        guard Self.isVersionName(version) else { throw ShelfError("not a version: \(version)") }
        let source = root.appendingPathComponent(version, isDirectory: true)
        let incoming = binParts(in: source)
        guard incoming.contains("rv"), incoming.contains("rv-cli"), incoming.contains("rvd") else {
            throw ShelfError("\(version) on the shelf is missing rv, rv-cli or rvd")
        }
        let leaving = Set(binParts(in: bin)).subtracting(incoming)
        for name in incoming where name != "rvd" {
            try swapIn(source.appendingPathComponent(name), at: bin.appendingPathComponent(name))
        }
        for name in leaving where name != "rvd" {
            try files.removeItem(at: bin.appendingPathComponent(name))
        }
        let app = source.appendingPathComponent(Self.approvalsApp)
        if files.fileExists(atPath: app.path) {
            try files.createDirectory(at: applications, withIntermediateDirectories: true)
            try swapIn(app, at: applications.appendingPathComponent(Self.approvalsApp))
        }
        // rvd last: the running rvd exits once its binary changes, and
        // launchd or systemd start this one.
        try swapIn(source.appendingPathComponent("rvd"), at: bin.appendingPathComponent("rvd"))
    }

    /// Takes `version` off the shelf.
    func drop(_ version: String) {
        guard Self.isVersionName(version) else { return }
        try? files.removeItem(at: root.appendingPathComponent(version, isDirectory: true))
    }

    /// Keeps the `keep` newest versions other than `current`.
    func prune(current: String) {
        for kept in kept().filter({ $0.version != current }).dropFirst(Self.keep) {
            drop(kept.version)
        }
        drop(current)
    }

    private func swapIn(_ source: URL, at destination: URL) throws {
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(InstallManifest.stagingName(destination.lastPathComponent))
        try? files.removeItem(at: staging)
        try files.copyItem(at: source, to: staging)
        var directory: ObjCBool = false
        if files.fileExists(atPath: destination.path, isDirectory: &directory), directory.boolValue {
            // rename(2) can't replace a non-empty directory.
            try files.removeItem(at: destination)
        }
        guard rename(staging.path, destination.path) == 0 else {
            throw ShelfError("couldn't put \(destination.lastPathComponent) in place (errno \(errno))")
        }
    }
}

struct ShelfError: Error, Equatable, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}
