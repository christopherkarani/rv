#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import RVFileStore

@Suite struct DescriptorIOTests {
    /// Bytes past one 64 KiB buffer, so both loops go round more than once.
    private static let long = (0..<200_003).map { UInt8(truncatingIfNeeded: $0 &* 31) }

    private func withFiles(_ bytes: [UInt8], _ body: (_ input: Int32, _ output: Int32, _ written: () throws -> [UInt8]) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-descriptor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("in")
        let target = folder.appendingPathComponent("out")
        try Data(bytes).write(to: source)
        let input = open(source.path, O_RDONLY | O_CLOEXEC)
        let output = open(target.path, O_WRONLY | O_CREAT | O_CLOEXEC, 0o600)
        defer {
            close(input)
            close(output)
        }
        try body(input, output) { [UInt8](try Data(contentsOf: target)) }
    }

    /// A pipe hands over at most 64 KiB per read, so the copy sees short reads.
    @Test func everyByteCrossesAPipe() async throws {
        var ends: [Int32] = [0, 0]
        try #require(pipe(&ends) == 0)
        let (reader, writer) = (ends[0], ends[1])
        let sent = Task.detached {
            defer { close(writer) }
            return writeAll(writer, Self.long)
        }
        try withFiles([]) { _, output, written in
            #expect(copyAll(from: reader, to: output) == .copied(Self.long.count))
            let copy = try written()
            #expect(copy == Self.long)
        }
        close(reader)
        #expect(await sent.value)
    }

    @Test func copyStopsAtItsLimit() throws {
        try withFiles(Self.long) { input, output, written in
            #expect(copyAll(from: input, to: output, limit: Self.long.count) == .copied(Self.long.count))
            let copy = try written()
            #expect(copy == Self.long)
        }
        try withFiles(Self.long) { input, output, written in
            #expect(copyAll(from: input, to: output, limit: Self.long.count - 1) == .tooLarge)
            let kept = try written().count
            #expect(kept < Self.long.count)
        }
        try withFiles([]) { input, output, _ in
            #expect(copyAll(from: input, to: output, limit: 0) == .copied(0))
        }
    }

    @Test func aFailedDescriptorIsAFailure() throws {
        try withFiles([1]) { input, output, _ in
            // The input is open for reading only, the output for writing only.
            #expect(writeAll(input, [1]) == false)
            #expect(copyAll(from: output, to: output) == .failed(errno: EBADF))
            #expect(copyAll(from: input, to: input) == .failed(errno: EBADF))
            #expect(writeAll(output, []))
        }
    }
}
