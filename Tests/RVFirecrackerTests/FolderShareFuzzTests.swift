import Foundation
import Glibc
import RVTestLaws
import Testing
@testable import RVFirecracker

/// Seeded fuzz over the folder with Claude's login: whatever a box sends, it
/// stays in the folder and within its limits. The libFuzzer twin is
/// `Fuzz/FolderShare` (docs/fuzzing.md); both hold the same properties, so
/// a crash file replays here through `violations(_:base:)`.
@Suite("Folder share fuzz")
struct FolderShareFuzzTests {
    /// The first node and the first open file get these numbers.
    private static let messages: [FuseMessage] = [
        .create("a", O_RDWR | O_CREAT | O_EXCL), .write(3, at: 0, [1, 2, 3]), .read(3), .rename("a", to: "b"),
        .lookup("b"), .open(2, O_WRONLY | O_APPEND), .write(4, at: 190, [UInt8](repeating: 9, count: 11)),
        FuseMessage(18, node: 2) { $0.long(3) }, .forget(2, 1), .resize(2, 200), .change(2, valid: 1 << 5, modified: 9),
        FuseMessage(9) { $0.words(0o700, 0); $0.name("d") }, .create("x", O_WRONLY | O_CREAT, in: 3),
        FuseMessage(27) { $0.words(0, 0) }, .read(5, code: 28), FuseMessage(10) { $0.name("b") },
        FuseMessage(11) { $0.name("d") }, .rename("../secret", to: "s"), .lookup(".."), .rename("b", to: "c", keeping: true),
        FuseMessage(42) { $0.words(1, 0); $0.longs(2, 1) }, FuseMessage(17), FuseMessage(6) { $0.name("l"); $0.name("/etc") },
    ]
    private static let seeds = [Array(messages.prefix(9)), messages, Array(messages.reversed())].map {
        $0.flatMap(\.bytes)
    }
    private static let dictionary = messages.map(\.bytes) + [Array("../secret".utf8), [0xff, 0xff, 0xff, 0xff], [1, 0, 0, 0]]

    private func withFolder(_ body: (String) throws -> Void) rethrows {
        let base = NSTemporaryDirectory() + "rv-share-fuzz-\(UUID().uuidString)"
        FolderShareProperties.prepare(base)
        defer { try? FileManager.default.removeItem(atPath: base) }
        try body(base)
    }

    @Test func seedsKeepEveryProperty() {
        withFolder { base in
            for seed in Self.seeds {
                #expect(FolderShareProperties.violations(seed, base: base).isEmpty, "\(FuzzMutator.describe(seed))")
            }
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func mutatedInputsKeepEveryProperty() throws {
        let budget = FuzzBudget.resolve(defaultSeed: 0x6E57_F4A3_0002, defaultIterations: 4_000)
        var random = SplitMix64(seed: budget.seed)
        var failures: [String] = []
        try withFolder { base in
            for _ in 0..<budget.iterations {
                let bytes = FuzzMutator.mutate(
                    try #require(Self.seeds.randomElement(using: &random)), seeds: Self.seeds,
                    dictionary: Self.dictionary, maxLength: 4_096, using: &random)
                let broken = FolderShareProperties.violations(bytes, base: base)
                if broken.isEmpty == false { failures.append("\(broken) \(FuzzMutator.describe(bytes))") }
            }
        }
        #expect(failures.isEmpty, "\(budget.failure(failures, "failures") ?? "")")
    }
}

/// Identical in Fuzz/FolderShare/FolderShareFuzz.swift.
enum FolderShareProperties {
    static let limits = FolderShare.Limits(entries: 4, fileBytes: 200, nodes: 6, open: 3)

    /// What went wrong when a guest sent `bytes`, after its first words, to
    /// a share of the empty folder `base`/share.
    static func violations(_ bytes: [UInt8], base: String) -> [String] {
        let path = base + "/share"
        guard case .success(let folder) = SharedFolder.open(path, limits: limits, owner: .init(user: 1000, group: 1000))
        else { return ["the folder did not open"] }
        var server = FolderShareServer(folder: folder)
        var broken: [String] = []
        var rest = hello + bytes
        while let length = try? FuseRequest.length(rest.prefix(4)), length <= rest.count {
            guard let request = try? FuseRequest(Array(rest.prefix(length))),
                let answer = try? server.answer(request)
            else {
                // Nothing to say, or the end of the share.
                rest.removeFirst(length)
                continue
            }
            let says = answer.prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
            if says != answer.count || answer.count > 16 + FuseWire.maximumData { broken.append("a length of \(says)") }
            let unique = answer[8..<16].reversed().reduce(0 as UInt64) { $0 << 8 | UInt64($1) }
            if unique != request.unique { broken.append("an answer to \(unique)") }
            rest.removeFirst(length)
        }
        broken += left(in: path)
        if names(base) != ["secret", "share"] || contents(base + "/secret") != "secret" {
            broken.append("something beside the folder changed")
        }
        return broken
    }

    /// INIT, version 7.45.
    static let hello: [UInt8] = [56, 0, 0, 0, 26, 0, 0, 0] + [UInt8](repeating: 0, count: 32)
        + [7, 0, 0, 0, 45, 0, 0, 0] + [UInt8](repeating: 0, count: 8)

    static func prepare(_ base: String) {
        let files = FileManager.default
        try? files.createDirectory(
            atPath: base + "/share", withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = files.createFile(atPath: base + "/secret", contents: Data("secret".utf8))
    }

    private static func names(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
    }

    private static func contents(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    /// Checks what the guest left in the folder, and empties it.
    private static func left(in path: String) -> [String] {
        let names = names(path)
        var broken = names.count > limits.entries ? ["\(names.count) entries"] : []
        for name in names {
            var info = stat()
            _ = lstat(path + "/" + name, &info)
            let kind = info.st_mode & S_IFMT
            if kind != S_IFREG, kind != S_IFDIR { broken.append("a file of kind \(kind)") }
            if kind == S_IFREG, info.st_size > Int(limits.fileBytes) { broken.append("\(info.st_size) bytes") }
            if remove(path + "/" + name) != 0 { broken.append("a folder with something in it") }
        }
        return broken
    }
}
