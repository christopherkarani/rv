import Containerization
import ContainerizationArchive
import ContainerizationExtras
import ContainerizationOCI
import CryptoKit
import Darwin
import Foundation
import RVMicroVMCore

struct AssetError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// Root filesystem capacity. The ext4 file is sparse, and every launch gets
/// a clonefile copy, so unused capacity costs nothing.
let rootfsCapacity: UInt64 = 8.gib()
let guestPlatform = Platform(arch: "arm64", os: "linux")

/// Downloads, verifies and caches everything a launch needs. The launch
/// path never touches the network: `run` only reads what this wrote.
/// Every file is written to a temporary name and renamed into place.
struct AssetPreparer {
    let layout: MicroVMLayout
    let reporter: PrepareReporter

    init(layout: MicroVMLayout, reporter: PrepareReporter? = nil) {
        self.layout = layout
        self.reporter = reporter ?? PrepareReporter(layout: layout)
    }

    /// Layers and the kernel archive download here, `<digest>.partial`,
    /// and stay until whole, so a dropped or stopped download picks up
    /// where it was.
    var downloads: URL { layout.root.appendingPathComponent("downloads", isDirectory: true) }

    func prepare(image reference: String?, relayBinary: URL, layoutDirectory: URL? = nil) async throws {
        try FileManager.default.createDirectory(at: layout.root, withIntermediateDirectories: true)
        // One prepare at a time. A second rv waits for the first and shows
        // the first one's bytes, then finds the files ready.
        let lock = try await FileLock.acquire(path: layout.lockFile, reporter: reporter)
        defer {
            reporter.finish()
            lock.release()
        }
        try installGuestRelay(from: relayBinary)
        try await prepareKernel()
        let contentStore = try LocalContentStore(path: layout.store.appendingPathComponent("content"))
        let store = try ImageStore(path: layout.store, contentStore: contentStore)
        try await prepareInitfs(store: store)
        if let reference, let layoutDirectory {
            try await loadImage(reference, from: layoutDirectory, store: store)
        }
        if let reference {
            try await prepareImage(reference, store: store, contentStore: contentStore)
        }
        reporter.ready()
    }

    /// Loads an OCI image layout (`docker buildx build --output
    /// type=oci,tar=false,dest=<dir>`) and stores it under `reference`, so
    /// rv's agent image can be tried before it is published.
    private func loadImage(_ reference: String, from directory: URL, store: ImageStore) async throws {
        report("loading \(directory.path) as \(reference)")
        let loaded = try await store.load(from: directory)
        guard let image = loaded.first(where: { $0.reference == reference }) ?? loaded.first else {
            throw AssetError("\(directory.path) holds no image")
        }
        if image.reference != reference {
            _ = try await store.tag(existing: image.reference, new: reference)
        }
    }

    private func installGuestRelay(from source: URL) throws {
        guard FileManager.default.isExecutableFile(atPath: source.path) else {
            throw AssetError("guest relay binary not found at \(source.path)")
        }
        try FileManager.default.createDirectory(at: layout.guestTools, withIntermediateDirectories: true)
        if FileManager.default.contentsEqual(atPath: source.path, andPath: layout.guestRelay.path) { return }
        let staged = layout.guestTools.appendingPathComponent(".\(MicroVMGuest.relayName).\(getpid())")
        try? FileManager.default.removeItem(at: staged)
        try FileManager.default.copyItem(at: source, to: staged)
        guard chmod(staged.path, 0o755) == 0, rename(staged.path, layout.guestRelay.path) == 0 else {
            throw AssetError("cannot install guest relay: \(String(cString: strerror(errno)))")
        }
    }

    private func prepareKernel() async throws {
        if (try? sha256(of: layout.kernel)) == MicroVMPins.kernelSHA256 { return }
        try FileManager.default.createDirectory(at: layout.kernelDirectory, withIntermediateDirectories: true)
        let downloaded = downloads.appendingPathComponent("\(MicroVMPins.kernelArchiveSHA256).partial")
        // Whole already when an earlier prepare stopped after the download.
        // Asking the server for more would answer 416 and start it over.
        if (try? sha256(of: downloaded)) != MicroVMPins.kernelArchiveSHA256 {
            report("downloading guest kernel (kata-containers 3.32.0, ~700 MB, once)")
            reporter.begin(.kernel, done: fileSize(downloaded), total: 0)
            _ = try await ResumableDownload(reporter: reporter).fetch(
                MicroVMPins.kernelArchiveURL, into: downloaded, expectedSize: nil)
            let archiveDigest = try sha256(of: downloaded)
            guard archiveDigest == MicroVMPins.kernelArchiveSHA256 else {
                try? FileManager.default.removeItem(at: downloaded)
                throw DownloadFailure(kind: .verify, description: "kernel archive digest mismatch: got \(archiveDigest)")
            }
        }
        defer { try? FileManager.default.removeItem(at: downloaded) }
        let staged = layout.kernelDirectory.appendingPathComponent(".vmlinux.\(getpid())")
        defer { try? FileManager.default.removeItem(at: staged) }
        try extractMember(MicroVMPins.kernelMemberPath, from: downloaded, to: staged)
        let kernelDigest = try sha256(of: staged)
        guard kernelDigest == MicroVMPins.kernelSHA256 else {
            throw AssetError("kernel digest mismatch: got \(kernelDigest)")
        }
        guard rename(staged.path, layout.kernel.path) == 0 else {
            throw AssetError("cannot install kernel: \(String(cString: strerror(errno)))")
        }
    }

    private func extractMember(_ member: String, from archive: URL, to destination: URL) throws {
        let reader = try ArchiveReader(file: archive)
        for (entry, stream) in reader.makeStreamingIterator() {
            guard let path = entry.path, path == member || path == "./\(member)" else { continue }
            guard FileManager.default.createFile(atPath: destination.path, contents: nil),
                let handle = FileHandle(forWritingAtPath: destination.path)
            else { throw AssetError("cannot create \(destination.path)") }
            defer { try? handle.close() }
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 1 << 20)
            defer { buffer.deallocate() }
            while true {
                let count = stream.read(buffer, maxLength: 1 << 20)
                if count < 0 { throw AssetError("kernel archive is corrupt") }
                if count == 0 { break }
                try handle.write(contentsOf: Data(bytesNoCopy: buffer, count: count, deallocator: .none))
            }
            return
        }
        try reader.throwIfStreamFailed()
        throw AssetError("kernel archive has no \(member)")
    }

    private func prepareInitfs(store: ImageStore) async throws {
        if FileManager.default.fileExists(atPath: layout.initfs.path) { return }
        report("fetching \(MicroVMPins.initImageReference)")
        let directory = layout.initfs.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(".initfs.\(getpid()).ext4")
        try? FileManager.default.removeItem(at: staged)
        defer { try? FileManager.default.removeItem(at: staged) }
        reporter.begin(.initfs, done: 0, total: 0)
        let reporter = self.reporter
        let initImage = try await retryingNetwork(reporter: reporter) {
            try await store.getInitImage(reference: MicroVMPins.initImageReference, progress: { events in
                for event in events {
                    switch event {
                    case .addSize(let bytes): reporter.add(bytes)
                    case .addTotalSize(let bytes): reporter.addTotal(bytes)
                    default: break
                    }
                }
            })
        }
        _ = try await initImage.initBlock(at: staged, for: .linuxArm)
        guard rename(staged.path, layout.initfs.path) == 0 else {
            throw AssetError("cannot install init filesystem: \(String(cString: strerror(errno)))")
        }
        // Drop init filesystems cached under an older pin.
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        where name.hasPrefix("vminit-") && name.hasSuffix(".ext4") && name != layout.initfs.lastPathComponent {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    private func prepareImage(_ reference: String, store: ImageStore, contentStore: LocalContentStore) async throws {
        let image: Containerization.Image
        if let cached = try await store.getOrNil(reference: reference) {
            image = cached
        } else {
            report("pulling \(reference)")
            image = try await pull(reference, store: store, contentStore: contentStore)
        }
        guard let destination = layout.rootfs(forDigest: image.digest) else {
            throw AssetError("unsupported image digest \(image.digest)")
        }
        if FileManager.default.fileExists(atPath: destination.path) { return }
        report("unpacking \(reference)")
        reporter.unpacking(.image)
        try FileManager.default.createDirectory(at: layout.rootfsCache, withIntermediateDirectories: true)
        let staged = layout.rootfsCache.appendingPathComponent(".\(destination.lastPathComponent).\(getpid())")
        try? FileManager.default.removeItem(at: staged)
        defer { try? FileManager.default.removeItem(at: staged) }
        _ = try await EXT4Unpacker(capacityInBytes: rootfsCapacity).unpack(image, for: guestPlatform, at: staged)
        guard rename(staged.path, destination.path) == 0 else {
            throw AssetError("cannot install root filesystem: \(String(cString: strerror(errno)))")
        }
    }

    /// `ImageStore.pull`, with rv's client: layers resume after a dropped
    /// connection (and after Ctrl-C, on the next launch), and the bytes go
    /// to `reporter`. The library's own pull keeps nothing when one layer
    /// fails, so a 1 GB image over a slow link could never finish.
    private func pull(_ reference: String, store: ImageStore, contentStore: LocalContentStore) async throws -> Containerization.Image {
        let parsed = try Reference.parse(reference)
        guard let host = parsed.resolvedDomain, let tag = parsed.tag ?? parsed.digest else {
            throw AssetError("invalid image reference \(reference)")
        }
        let name = parsed.path
        let inner = try RegistryClient(
            reference: reference, insecure: false, auth: nil,
            tlsConfiguration: TLSUtils.makeEnvironmentAwareTLSConfiguration())
        let client = ResumingRegistryClient(inner: inner, registryHost: host, downloads: downloads, reporter: reporter)
        let matcher = createPlatformMatcher(for: guestPlatform)
        let root = try await client.retrying { try await inner.resolve(name: name, tag: tag) }
        // What this launch will download, less what is already here.
        let blobs = try await layerDescriptors(root: root, name: name, client: client, matcher: matcher)
        var total: Int64 = 0
        var have: Int64 = 0
        var layersHere = 0
        for (index, blob) in blobs.enumerated() {
            total += blob.size
            if try await contentStore.get(digest: blob.digest) != nil {
                have += blob.size
                if index > 0 { layersHere += 1 }
            } else if let hex = MicroVMDigest.hex(blob.digest) {
                have += min(blob.size, fileSize(downloads.appendingPathComponent("\(hex).partial")))
            }
        }
        reporter.begin(.image, done: have, total: total)
        // `blobs` is the config, then the layers.
        reporter.layers(done: layersHere, total: blobs.count - 1)
        let (id, ingest) = try await contentStore.newIngestSession()
        let operation = ImageStore.ImportOperation(
            name: name, contentStore: contentStore, client: client, ingestDir: ingest, progress: nil)
        do {
            let index = try await operation.import(root: root, matcher: matcher)
            _ = try await contentStore.completeIngestSession(id)
            return try await store.create(description: Image.Description(reference: reference, descriptor: index))
        } catch {
            try? await contentStore.cancelIngestSession(id)
            throw error
        }
    }

    /// The config and layers of the image's guest-platform manifest.
    private func layerDescriptors(
        root: Descriptor, name: String, client: ResumingRegistryClient, matcher: (Platform) -> Bool
    ) async throws -> [Descriptor] {
        var manifest = root
        if root.mediaType == MediaTypes.index || root.mediaType == MediaTypes.dockerManifestList {
            let index: Index = try await client.fetch(name: name, descriptor: root)
            guard let found = index.manifests.first(where: { $0.platform.map(matcher) ?? false }) else {
                throw AssetError("\(name) has no image for this Mac's guest (linux/arm64)")
            }
            manifest = found
        }
        let content: Manifest = try await client.fetch(name: name, descriptor: manifest)
        return [content.config] + content.layers
    }
}

/// `work`, tried again when the connection drops.
func retryingNetwork<T>(reporter: PrepareReporter, _ work: () async throws -> T) async throws -> T {
    let policy = MicroVMDownloadRetry.standard
    var attempt = 1
    while true {
        do {
            return try await work()
        } catch {
            guard isNetworkError(error), attempt < policy.limit, Task.isCancelled == false else { throw error }
            attempt += 1
            reporter.retrying(attempt: attempt, limit: policy.limit)
            try await Task.sleep(nanoseconds: UInt64(policy.delay(beforeAttempt: attempt) * 1_000_000_000))
        }
    }
}

/// Readiness of the cached assets, without network access.
struct AssetStatus {
    let layout: MicroVMLayout

    /// Problems that would stop `run`, empty when ready.
    func problems(image reference: String?) async -> [String] {
        var problems: [String] = []
        let files = FileManager.default
        if !files.fileExists(atPath: layout.kernel.path) { problems.append("guest kernel is not installed") }
        if !files.fileExists(atPath: layout.initfs.path) { problems.append("guest init filesystem is not installed") }
        if !files.isExecutableFile(atPath: layout.guestRelay.path) { problems.append("guest relay is not installed") }
        guard let reference else { return problems }
        do {
            _ = try await cachedRootfs(reference)
        } catch {
            problems.append("\(error)")
        }
        return problems
    }

    /// The image and its cached root filesystem, or an error naming what to prepare.
    func cachedRootfs(_ reference: String) async throws -> (Containerization.Image, URL) {
        let store = try ImageStore(path: layout.store)
        guard let image = try await store.getOrNil(reference: reference),
            let rootfs = layout.rootfs(forDigest: image.digest),
            FileManager.default.fileExists(atPath: rootfs.path)
        else {
            throw AssetError("image \(reference) is not prepared")
        }
        return (image, rootfs)
    }
}

func sha256(of file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
        hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

/// Exclusive advisory lock that serializes `prepare` runs.
final class FileLock {
    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    /// Takes the lock. When another prepare holds it, says so once
    /// (`reporter.waiting`) and passes that one's progress on until it is
    /// free, instead of blocking with nothing on screen.
    static func acquire(path: URL, reporter: PrepareReporter) async throws -> FileLock {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(path.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw AssetError("cannot open \(path.path): \(String(cString: strerror(errno)))") }
        var said = false
        while true {
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return FileLock(descriptor: descriptor) }
            guard errno == EWOULDBLOCK || errno == EINTR else {
                let reason = String(cString: strerror(errno))
                close(descriptor)
                throw AssetError("cannot lock \(path.path): \(reason)")
            }
            if said == false {
                reporter.waiting()
                said = true
            }
            reporter.relayOther()
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                close(descriptor)
                throw error
            }
        }
    }

    init(path: URL) throws {
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        descriptor = open(path.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw AssetError("cannot open \(path.path): \(String(cString: strerror(errno)))") }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else {
                close(descriptor)
                throw AssetError("cannot lock \(path.path): \(String(cString: strerror(errno)))")
            }
        }
    }

    func release() {
        close(descriptor)
    }
}
