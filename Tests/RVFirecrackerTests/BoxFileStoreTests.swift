import Crypto
import Foundation
import RVBoxHost
import RVMicroVMCore
import Testing
@testable import RVFirecracker

@Suite("Firecracker pins")
struct FirecrackerPinsTests {
    /// The image build and the boot proof read this file.
    @Test("rv downloads what the boot proof ran", arguments: ["x86_64", "aarch64"])
    func sameAsTheProof(architecture: String) throws {
        let table = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Packages/rv-microvm/image/linux-assets.tsv")
        let rows = try String(contentsOf: table, encoding: .utf8).split(separator: "\n")
            .map { $0.split(separator: "\t").map(String.init) }
        let firecracker = try #require(rows.first { $0.count == 5 && $0[0] == architecture && $0[1] == "firecracker" })
        let kernel = try #require(rows.first { $0.count == 5 && $0[0] == architecture && $0[1] == "kernel" })
        let pins = try #require(FirecrackerPins.pins(for: architecture))
        #expect(pins.archive.sha256 == firecracker[2])
        #expect(pins.member == firecracker[3])
        #expect(pins.archive.url.absoluteString == firecracker[4])
        #expect(pins.kernelSHA256 == kernel[2])
    }

    @Test("a pin that could not be checked is no pin", arguments: [
        ("http://example.com/a", String(repeating: "a", count: 64), Int64(1)),
        ("https://example.com/a", String(repeating: "a", count: 63), 1),
        ("https://example.com/a", String(repeating: "A", count: 64), 1),
        ("https://example.com/a", String(repeating: "a", count: 64), 0),
        ("", String(repeating: "a", count: 64), 1),
    ])
    func badPins(url: String, sha256: String, bytes: Int64) {
        #expect(PinnedFile(BoxAgentImage.Download(url: url, sha256: sha256, bytes: bytes)) == nil)
    }
}

/// Without the network: a download that is whole already is only checked, so
/// a file placed in `downloads` stands for one that arrived.
@Suite("Box files")
struct BoxFileStoreTests {
    private let root: URL
    private let store: BoxFileStore
    private let image: BoxImage
    private let imageBytes = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })

    /// A store whose Firecracker is a real `.tar.gz` made here, with pins to
    /// match, and whose kernel is a few bytes.
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("rv-files-\(UUID().uuidString)")
        let layout = MicroVMLayout(root: root)
        let source = root.appendingPathComponent("source/release")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let program = Data("#!/bin/sh\necho Firecracker\n".utf8)
        try program.write(to: source.appendingPathComponent("firecracker"))
        let archive = root.appendingPathComponent("firecracker.tgz")
        let tar = Process()
        tar.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        tar.arguments = ["tar", "-czf", archive.path, "-C", source.deletingLastPathComponent().path, "release/firecracker"]
        try tar.run()
        tar.waitUntilExit()
        try #require(tar.terminationStatus == 0)
        let packed = try Data(contentsOf: archive)
        let kernel = Data("a kernel".utf8)
        let nowhere = try #require(URL(string: "https://rv.invalid/file"))
        store = BoxFileStore(
            layout: layout, architecture: "x86_64",
            pins: FirecrackerPins(
                archive: PinnedFile(url: nowhere, sha256: Self.sha256(packed), bytes: Int64(packed.count)),
                member: "release/firecracker", binarySHA256: Self.sha256(program), kernelSHA256: Self.sha256(kernel)))
        image = BoxImage(
            reference: "example.com/agent@sha256:1",
            root: PinnedFile(url: nowhere, sha256: Self.sha256(imageBytes), bytes: Int64(imageBytes.count)),
            kernel: PinnedFile(url: nowhere, sha256: Self.sha256(kernel), bytes: Int64(kernel.count)))
        try FileManager.default.createDirectory(at: store.downloads, withIntermediateDirectories: true)
        try arrive(packed)
        try arrive(kernel)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func arrive(_ data: Data, as sha256: String? = nil) throws {
        try data.write(to: store.downloads.appendingPathComponent("\(sha256 ?? Self.sha256(data)).partial"))
    }

    private func reporter() -> PrepareReporter { PrepareReporter(layout: store.layout, environment: [:]) }

    private func mode(_ path: String) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber).intValue
    }

    private func remove() { try? FileManager.default.removeItem(at: root) }

    @Test("what arrived is checked, installed read-only and ready to boot")
    func prepare() async throws {
        defer { remove() }
        try arrive(imageBytes)
        #expect(throws: SetupError.self) { try store.bootFiles(image) }
        try await store.prepare(image, reporter: reporter())
        let files = try store.bootFiles(image)
        #expect(FileManager.default.contents(atPath: files.firecracker) == Data("#!/bin/sh\necho Firecracker\n".utf8))
        #expect(FileManager.default.contents(atPath: files.kernel) == Data("a kernel".utf8))
        #expect(FileManager.default.contents(atPath: files.root) == imageBytes)
        #expect(try mode(files.firecracker) == 0o500)
        #expect(try mode(files.kernel) == 0o400)
        #expect(try mode(files.root) == 0o400)
        #expect(try mode(store.folder.path) == 0o700)
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.downloads.path).isEmpty)
        // The second time there is nothing to fetch: the addresses lead nowhere.
        try await store.prepare(image, reporter: reporter())
    }

    @Test("bytes that do not match the pin are thrown away, and nothing is installed")
    func mismatch() async throws {
        defer { remove() }
        var other = imageBytes
        other[100_000] ^= 1
        try arrive(other, as: Self.sha256(imageBytes))
        let failure = await #expect(throws: DownloadFailure.self) { try await store.prepare(image, reporter: reporter()) }
        #expect(failure?.kind == .verify)
        #expect(throws: SetupError.self) { try store.bootFiles(image) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.downloads.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.folder.path)
            .contains { $0.hasSuffix(".image") } == false)
    }

    @Test("a file that changed after it was checked does not boot", arguments: ["firecracker", "kernel", "image"])
    func changedLater(which: String) async throws {
        defer { remove() }
        try arrive(imageBytes)
        try await store.prepare(image, reporter: reporter())
        let files = try store.bootFiles(image)
        let path = ["firecracker": files.firecracker, "kernel": files.kernel, "image": files.root][which] ?? ""
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        #expect(throws: SetupError.self) { try store.bootFiles(image) }
    }

    @Test("an image whose times moved is hashed again, not downloaded again")
    func restored() async throws {
        defer { remove() }
        try arrive(imageBytes)
        try await store.prepare(image, reporter: reporter())
        let path = try store.imageFile(image)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: path)
        #expect(throws: SetupError.self) { try store.imageFile(image) }
        try await store.prepare(image, reporter: reporter())
        #expect(try store.imageFile(image) == path)
    }

    @Test("a second prepare waits for the first")
    func waits() async throws {
        defer { remove() }
        try arrive(imageBytes)
        let held = try await PrepareLock.acquire(path: store.layout.lockFile, reporter: reporter())
        let second = Task { try await store.prepare(image, reporter: reporter()) }
        try await Task.sleep(for: .milliseconds(600))
        #expect(throws: SetupError.self) { try store.bootFiles(image) }
        held.release()
        try await second.value
        _ = try store.bootFiles(image)
    }

    // MARK: Files built here

    /// What `build-linux.sh` leaves.
    private func build(_ root: Data) throws -> URL {
        let folder = self.root.appendingPathComponent("built-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let kernel = Data("a kernel".utf8)
        try root.write(to: folder.appendingPathComponent("agent.erofs"))
        try kernel.write(to: folder.appendingPathComponent("kernel"))
        let files = BoxAgentImage.LinuxFiles(
            root: .init(url: "https://rv.invalid/v/agent.erofs", sha256: Self.sha256(root), bytes: Int64(root.count)),
            kernel: .init(url: "https://rv.invalid/v/kernel", sha256: Self.sha256(kernel), bytes: Int64(kernel.count)))
        try JSONEncoder().encode(["x86_64": files]).write(to: folder.appendingPathComponent("x86_64.json"))
        return folder
    }

    @Test("an image no release published boots from a build here, and only that image")
    func builtHere() async throws {
        defer { remove() }
        let unpublished = BoxImage(reference: "example.com/agent:next", root: nil)
        await #expect(throws: SetupError.self) { try await store.prepare(unpublished, reporter: reporter()) }
        try await store.prepare(unpublished, built: try build(imageBytes), reporter: reporter())
        #expect(FileManager.default.contents(atPath: try store.bootFiles(unpublished).root) == imageBytes)
        #expect(throws: SetupError.self) {
            try store.bootFiles(BoxImage(reference: "example.com/agent:other", root: nil))
        }
        // A newer build replaces it.
        let newer = Data("another image".utf8)
        try await store.prepare(unpublished, built: try build(newer), reporter: reporter())
        #expect(FileManager.default.contents(atPath: try store.bootFiles(unpublished).root) == newer)
    }

    @Test("a build here never stands in for a published image")
    func builtHereAgainstAPin() async throws {
        defer { remove() }
        let failure = await #expect(throws: DownloadFailure.self) {
            try await store.prepare(image, built: try build(Data("another image".utf8)), reporter: reporter())
        }
        #expect(failure?.kind == .verify)
        #expect(throws: SetupError.self) { try store.bootFiles(image) }
        // The same bytes as the release's are welcome.
        try await store.prepare(image, built: try build(imageBytes), reporter: reporter())
        _ = try store.bootFiles(image)
    }

    @Test("a build whose file is not what its list says is refused")
    func builtHereChanged() async throws {
        defer { remove() }
        let folder = try build(imageBytes)
        try Data("changed".utf8).write(to: folder.appendingPathComponent("agent.erofs"))
        let unpublished = BoxImage(reference: "example.com/agent:next", root: nil)
        await #expect(throws: DownloadFailure.self) {
            try await store.prepare(unpublished, built: folder, reporter: reporter())
        }
        #expect(throws: SetupError.self) { try store.bootFiles(unpublished) }
    }

    @Test("rv knows its own image and add-ons, and no other")
    func named() throws {
        let agent = try #require(BoxImage.named(BoxAgentImage.current.reference, architecture: "x86_64"))
        #expect(agent.isAddon == false)
        let swift = try #require(BoxAgentImage.current.addons.first)
        #expect(BoxImage.named(swift.reference, architecture: "x86_64")?.isAddon == true)
        #expect(BoxImage.named("docker.io/library/alpine:3.20", architecture: "x86_64") == nil)
    }
}
