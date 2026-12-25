import Crypto
import Foundation
import Glibc
import RVBoxHost
import RVMicroVMCore

/// An image a box on this host can be made of: rv's agent image, or one of
/// its add-ons. Linux boots no other, because a box needs the image as one
/// file that rv's own release made (`build-linux.sh`).
package struct BoxImage: Equatable, Sendable {
    /// What the launch calls it, by digest once a release pinned one.
    package let reference: String
    /// Nil until a release published it for this architecture.
    package let root: PinnedFile?
    /// The guest's kernel comes with the agent image; an add-on has none.
    package let isAddon: Bool
    package let kernel: PinnedFile?

    package init(reference: String, root: PinnedFile?, isAddon: Bool = false, kernel: PinnedFile? = nil) {
        self.reference = reference
        self.root = root
        self.isAddon = isAddon
        self.kernel = kernel
    }

    /// The image `reference` names, or nil when this rv does not know it.
    package static func named(
        _ reference: String, in image: BoxAgentImage = .current, architecture: String
    ) -> BoxImage? {
        if reference == image.reference {
            let files = image.linux[architecture]
            return BoxImage(
                reference: reference, root: files.flatMap { PinnedFile($0.root) },
                kernel: files.flatMap { PinnedFile($0.kernel) })
        }
        guard let addon = image.addons.first(where: { $0.reference == reference }) else { return nil }
        return BoxImage(
            reference: reference, root: addon.linux[architecture].flatMap { PinnedFile($0) }, isAddon: true)
    }
}

/// What every box on this host boots from, each file checked.
package struct BoxBootFiles: Equatable, Sendable {
    package var firecracker: String
    package var kernel: String
    /// The agent image, read-only and shared by every box.
    package var root: String
}

/// Firecracker, the guest kernel and the images under
/// `~/.config/rv/microvm/images`, each named by its SHA-256.
///
/// `prepare` is the only part that uses the network. A file gets its name
/// only after its bytes matched it, so a download that was cut short or
/// changed never has one. Firecracker and the kernel are hashed again before
/// each boot. The image is too big for that: rv notes its inode and times
/// when it hashed it, and hashes it again only when they differ.
package struct BoxFileStore: Sendable {
    package let layout: MicroVMLayout
    package let architecture: String
    let pins: FirecrackerPins

    /// Nil on an architecture rv has no Firecracker for.
    package init?(layout: MicroVMLayout, architecture: String = FirecrackerPins.hostArchitecture) {
        guard let pins = FirecrackerPins.pins(for: architecture) else { return nil }
        self.init(layout: layout, architecture: architecture, pins: pins)
    }

    init(layout: MicroVMLayout, architecture: String, pins: FirecrackerPins) {
        self.layout = layout
        self.architecture = architecture
        self.pins = pins
    }

    enum Kind: String {
        case firecracker, kernel, image

        var mode: mode_t { self == .firecracker ? 0o500 : 0o400 }
    }

    var folder: URL { layout.root.appendingPathComponent("images", isDirectory: true) }
    var downloads: URL { layout.root.appendingPathComponent("downloads", isDirectory: true) }
    var firecracker: URL { file(pins.binarySHA256, .firecracker) }
    var kernel: URL { file(pins.kernelSHA256, .kernel) }

    func file(_ sha256: String, _ kind: Kind) -> URL {
        folder.appendingPathComponent("\(sha256).\(kind.rawValue)")
    }

    // MARK: Boot

    /// The files for a box of `image`, or why it cannot start.
    package func bootFiles(_ image: BoxImage) throws -> BoxBootFiles {
        guard (try? sha256(of: firecracker)) == pins.binarySHA256 else {
            throw SetupError("Firecracker is not downloaded yet, or its file changed")
        }
        guard (try? sha256(of: kernel)) == pins.kernelSHA256 else {
            throw SetupError("the guest kernel is not downloaded yet, or its file changed")
        }
        return BoxBootFiles(firecracker: firecracker.path, kernel: kernel.path, root: try imageFile(image))
    }

    /// The image's file, as rv last hashed it.
    package func imageFile(_ image: BoxImage) throws -> String {
        guard let sha256 = image.root?.sha256 ?? loaded()[image.reference] else {
            throw SetupError("\(image.reference) is not published for Linux on \(architecture) yet")
        }
        guard isNoted(sha256) else {
            throw SetupError("\(image.reference) is not downloaded yet, or its file changed")
        }
        return file(sha256, .image).path
    }

    /// Whether the image is as rv last hashed it.
    private func isNoted(_ sha256: String) -> Bool {
        let file = file(sha256, .image)
        guard let now = FileMark(file) else { return false }
        return now == FileMark.noted(beside: file)
    }

    // MARK: Prepare

    /// Gets what is missing for `image`, or only Firecracker without one.
    /// `built` is a folder `build-linux.sh` wrote, to read instead of
    /// downloading: a published image must still match its pin.
    package func prepare(_ image: BoxImage?, built: URL? = nil, reporter: PrepareReporter) async throws {
        for folder in [layout.root, folder, downloads] {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        // One prepare at a time. A second rv waits for the first and shows
        // the first one's bytes, then finds the files ready.
        let lock = try await PrepareLock.acquire(path: layout.lockFile, reporter: reporter)
        defer {
            reporter.finish()
            lock.release()
        }
        try await getFirecracker(reporter)
        if let image {
            if let built {
                try install(image, built: built, reporter)
            } else {
                try await download(image, reporter)
            }
        }
        reporter.ready()
    }

    private func getFirecracker(_ reporter: PrepareReporter) async throws {
        if (try? sha256(of: firecracker)) == pins.binarySHA256 { return }
        let archive = try await fetch(pins.archive, as: .initfs, reporter)
        defer { try? FileManager.default.removeItem(at: archive) }
        let staged = try stage(.firecracker)
        defer { try? FileManager.default.removeItem(at: staged) }
        try unpack(pins.member, of: archive, to: staged)
        try install(staged, pins.binarySHA256, .firecracker)
    }

    private func download(_ image: BoxImage, _ reporter: PrepareReporter) async throws {
        if image.isAddon == false, (try? sha256(of: kernel)) != pins.kernelSHA256 {
            guard let pinned = image.kernel, pinned.sha256 == pins.kernelSHA256 else { throw notPublished(image) }
            try install(try await fetch(pinned, as: .kernel, reporter), pinned.sha256, .kernel)
        }
        if (try? imageFile(image)) != nil { return }
        guard let pinned = image.root else { throw notPublished(image) }
        if noteIfWhole(pinned.sha256, reporter) { return }
        let whole = try await fetch(pinned, as: .image, reporter)
        reporter.unpacking(.image)
        try install(whole, pinned.sha256, .image)
    }

    private func notPublished(_ image: BoxImage) -> SetupError {
        SetupError("\(image.reference) is not published for Linux on \(architecture) yet")
    }

    /// Downloads to `<sha256>.partial`, which stays until it is whole, so a
    /// dropped or stopped download goes on from there.
    private func fetch(_ file: PinnedFile, as asset: MicroVMPrepareAsset, _ reporter: PrepareReporter) async throws -> URL {
        let partial = downloads.appendingPathComponent("\(file.sha256).partial")
        // More than the whole file is not the start of it.
        if fileSize(partial) > file.bytes { try FileManager.default.removeItem(at: partial) }
        reporter.begin(asset, done: fileSize(partial), total: file.bytes)
        _ = try await ResumableDownload(reporter: reporter).fetch(file.url, into: partial, expectedSize: file.bytes)
        let found = try sha256(of: partial)
        guard found == file.sha256 else {
            try? FileManager.default.removeItem(at: partial)
            throw DownloadFailure(kind: .verify, description: "digest mismatch for \(file.url.lastPathComponent): got \(found)")
        }
        return partial
    }

    /// An image whose note is gone or no longer fits (a restored backup)
    /// may still be the right bytes: true when it is, and noted again.
    private func noteIfWhole(_ sha256: String, _ reporter: PrepareReporter) -> Bool {
        let file = file(sha256, .image)
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        reporter.unpacking(.image)
        guard (try? self.sha256(of: file)) == sha256, let mark = FileMark(file) else { return false }
        return mark.note(beside: file)
    }

    // MARK: Files made here

    /// Installs what `build-linux.sh` left in `built`.
    private func install(_ image: BoxImage, built: URL, _ reporter: PrepareReporter) throws {
        let list = built.appendingPathComponent("\(architecture).json")
        guard let data = FileManager.default.contents(atPath: list.path) else {
            throw SetupError("\(list.path) is missing: build-linux.sh writes it")
        }
        let root: BoxAgentImage.Download
        do {
            if image.isAddon {
                guard let found = try JSONDecoder().decode([String: BoxAgentImage.Download].self, from: data)[architecture]
                else { throw SetupError("\(list.path) names no file for \(architecture)") }
                root = found
            } else {
                guard let found = try JSONDecoder().decode([String: BoxAgentImage.LinuxFiles].self, from: data)[architecture]
                else { throw SetupError("\(list.path) names no files for \(architecture)") }
                root = found.root
                if (try? sha256(of: kernel)) != pins.kernelSHA256 {
                    try install(try copy(found.kernel, from: built, .kernel), pins.kernelSHA256, .kernel)
                }
            }
        } catch let error as DecodingError {
            throw SetupError("\(list.path) is not what build-linux.sh writes: \(error)")
        }
        // A release's pin decides what its image is. Only an image that has
        // none yet is taken as it was built here.
        let wanted = image.root?.sha256 ?? root.sha256
        guard MicroVMDigest.hex("sha256:\(wanted)") != nil else { throw SetupError("\(list.path) holds no SHA-256") }
        guard root.sha256 == wanted else {
            throw DownloadFailure(
                kind: .verify, description: "\(built.path) holds another build of \(image.reference) than this rv pins")
        }
        if isNoted(wanted) == false {
            reporter.unpacking(.image)
            try install(try copy(root, from: built, .image), wanted, .image)
        }
        guard image.root == nil else { return }
        var known = loaded()
        known[image.reference] = wanted
        try writeAtomically(String(decoding: try JSONEncoder().encode(known), as: UTF8.self), to: loadedList.path)
    }

    /// The images installed from a build here, by reference.
    private var loadedList: URL { folder.appendingPathComponent("built-here.json") }

    private func loaded() -> [String: String] {
        guard let data = FileManager.default.contents(atPath: loadedList.path),
            let known = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return known.filter { MicroVMDigest.hex("sha256:\($0.value)") != nil }
    }

    private func copy(_ file: BoxAgentImage.Download, from built: URL, _ kind: Kind) throws -> URL {
        guard let name = URL(string: file.url)?.lastPathComponent, name.isEmpty == false, name != "/", name != ".." else {
            throw SetupError("\(built.path) names no file")
        }
        let staged = try stage(kind)
        do {
            try FileManager.default.removeItem(at: staged)
            try FileManager.default.copyItem(at: built.appendingPathComponent(name), to: staged)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        return staged
    }

    // MARK: Installing

    /// An empty file beside its later name, for the owner alone.
    private func stage(_ kind: Kind) throws -> URL {
        let staged = folder.appendingPathComponent(".\(kind.rawValue).\(getpid())")
        try? FileManager.default.removeItem(at: staged)
        guard FileManager.default.createFile(atPath: staged.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw SetupError("cannot create \(staged.path)") }
        return staged
    }

    /// Gives `staged` its name once its bytes match it; removes it otherwise.
    private func install(_ staged: URL, _ expected: String, _ kind: Kind) throws {
        let found = try sha256(of: staged)
        guard found == expected else {
            try? FileManager.default.removeItem(at: staged)
            throw DownloadFailure(kind: .verify, description: "digest mismatch for the \(kind.rawValue): got \(found)")
        }
        let file = file(expected, kind)
        // unsafe: both get paths as C strings that live for the call.
        guard unsafe chmod(staged.path, kind.mode) == 0, unsafe rename(staged.path, file.path) == 0 else {
            throw SetupError("cannot install the \(kind.rawValue): \(errorText())")
        }
        guard kind == .image else { return }
        guard let mark = FileMark(file), mark.note(beside: file) else {
            throw SetupError("cannot write beside \(file.path)")
        }
    }

    /// One file of a `.tar.gz` whose SHA-256 matched, with the system's tar.
    private func unpack(_ member: String, of archive: URL, to destination: URL) throws {
        // The last is NixOS, which has no /usr/bin/tar.
        let folders = ["/usr/bin", "/bin", "/run/current-system/sw/bin"]
        guard let tar = folders.map({ $0 + "/tar" }).first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw SetupError("rv needs tar and gzip to unpack Firecracker, and found no tar")
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tar)
        process.arguments = ["-xzOf", archive.path, member]
        // tar finds gzip here.
        process.environment = ["PATH": folders.joined(separator: ":")]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw SetupError("\(tar) could not unpack Firecracker (it needs gzip too)")
        }
    }

    private func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), chunk.isEmpty == false {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// What the file system says of a file, which changes when its bytes do: a
/// write moves both times, and nobody but the kernel sets `changed`.
struct FileMark: Equatable, Codable {
    var device: UInt64
    var inode: UInt64
    var bytes: Int64
    var modified: [Int]
    var changed: [Int]

    /// Nil for anything but a regular file.
    init?(_ file: URL) {
        var info = stat()
        // unsafe: lstat gets the path as a C string and fills the local `info`.
        guard unsafe lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = UInt64(info.st_dev)
        inode = UInt64(info.st_ino)
        bytes = Int64(info.st_size)
        modified = [info.st_mtim.tv_sec, info.st_mtim.tv_nsec]
        changed = [info.st_ctim.tv_sec, info.st_ctim.tv_nsec]
    }

    private static func name(beside file: URL) -> String { file.path + ".checked" }

    /// The mark rv wrote when it hashed the file.
    static func noted(beside file: URL) -> FileMark? {
        FileManager.default.contents(atPath: name(beside: file)).flatMap { try? JSONDecoder().decode(FileMark.self, from: $0) }
    }

    func note(beside file: URL) -> Bool {
        guard let data = try? JSONEncoder().encode(self) else { return false }
        return (try? writeAtomically(String(decoding: data, as: UTF8.self), to: Self.name(beside: file))) != nil
    }
}
