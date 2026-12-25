#if canImport(CoreML)
import CryptoKit
import Foundation
import Testing
@testable import RVLaya

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// The production digest (`CompiledModelCache.sha256Hex`), not a test
/// stand-in: a digest that returns nil makes every install fail.
@Suite("Compiled model cache digest (real SHA-256)")
struct CompiledModelCacheDigestTests {
    private static func file(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-digest-\(UUID().uuidString)")
        try data.write(to: url)
        return url
    }

    @Test func emptyFile() throws {
        let url = try Self.file(Data())
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(CompiledModelCache.sha256Hex(of: url)
            == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    @Test func multiChunkFileMatchesOneShot() throws {
        let data = Data((0..<(3 << 20) + 12_345).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let url = try Self.file(data)
        defer { try? FileManager.default.removeItem(at: url) }
        let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #expect(CompiledModelCache.sha256Hex(of: url) == expected)
    }

    @Test func symlinkAndFifoAreNotRead() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-digest-odd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("target")
        try Data("abc".utf8).write(to: target)
        let link = dir.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(CompiledModelCache.sha256Hex(of: link) == nil)
        let fifo = dir.appendingPathComponent("fifo")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        #expect(CompiledModelCache.sha256Hex(of: fifo) == nil)
    }
}
#endif
