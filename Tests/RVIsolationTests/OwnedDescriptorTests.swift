#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolationCore
import Testing

/// Every check is made through a pipe: its read end sees the end of the
/// stream once no descriptor on the write end is left. Asking about a closed
/// number instead would race with other tests that reuse it.
@Suite struct OwnedDescriptorTests {
    private func pipeEnds() throws -> (reader: Int32, writer: Int32) {
        var ends: [Int32] = [-1, -1]
        try #require(pipe(&ends) == 0)
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        _ = fcntl(ends[0], F_SETFL, O_NONBLOCK)
        return (ends[0], ends[1])
    }

    private func owned(_ raw: Int32) throws -> OwnedDescriptor {
        guard let descriptor = OwnedDescriptor(raw) else { throw POSIXError(.EBADF) }
        return descriptor
    }

    private func isClosed(_ reader: Int32) -> Bool {
        var byte: UInt8 = 0
        return read(reader, &byte, 1) == 0
    }

    /// Waits a moment for it: a child another test spawns holds a copy of the
    /// write end from its fork to its exec.
    private func becomesClosed(_ reader: Int32) -> Bool {
        for _ in 0..<400 {
            if isClosed(reader) { return true }
            usleep(5_000)
        }
        return false
    }

    @Test func staysOpenForItsScopeAndClosesAfterIt() throws {
        let ends = try pipeEnds()
        defer { close(ends.reader) }
        do {
            let writer = try owned(ends.writer)
            let raw = writer.raw
            #expect(raw == ends.writer)
            #expect(isClosed(ends.reader) == false)
        }
        #expect(becomesClosed(ends.reader))
    }

    /// The last use of the value is not the end of its scope: a raw number
    /// taken from it stays usable until then, in an optimised build too.
    @Test func aLoanLastsAsLongAsTheScope() throws {
        let ends = try pipeEnds()
        defer { close(ends.reader) }
        let writer = try owned(ends.writer)
        let raw = writer.raw
        #expect(isClosed(ends.reader) == false)
        #expect(fcntl(raw, F_GETFD) != -1)
    }

    @Test func releaseHandsItOverOpen() throws {
        let ends = try pipeEnds()
        defer { close(ends.reader) }
        let raw = OwnedDescriptor(ends.writer)?.release()
        #expect(raw == ends.writer)
        #expect(isClosed(ends.reader) == false)
        close(ends.writer)
        #expect(becomesClosed(ends.reader))
    }

    @Test func replacingAValueClosesTheOldOne() throws {
        let first = try pipeEnds()
        let second = try pipeEnds()
        defer { close(first.reader); close(second.reader) }
        var current = try owned(first.writer)
        #expect(isClosed(first.reader) == false)
        current = try owned(second.writer)
        #expect(becomesClosed(first.reader))
        #expect(isClosed(second.reader) == false)
        _ = consume current
        #expect(becomesClosed(second.reader))
    }

    @Test func closingKeepsErrno() throws {
        let ends = try pipeEnds()
        defer { close(ends.reader) }
        func failWithDescriptorOpen() throws {
            let writer = try owned(ends.writer)
            _ = fcntl(writer.raw, F_GETFD)
            errno = ELOOP
        }
        try failWithDescriptorOpen()
        let reason = errno
        #expect(reason == ELOOP)
        #expect(OwnedDescriptor(-1)?.raw == nil)
    }

    @Test func aDuplicateClosesOnExecAndOnItsOwn() throws {
        let ends = try pipeEnds()
        defer { close(ends.reader) }
        do {
            let writer = try owned(ends.writer)
            do {
                guard let second = OwnedDescriptor(duplicating: writer.raw) else { throw POSIXError(.EBADF) }
                let raw = second.raw
                #expect(raw != ends.writer)
                #expect(fcntl(raw, F_GETFD) & FD_CLOEXEC != 0)
            }
            #expect(isClosed(ends.reader) == false)
        }
        #expect(becomesClosed(ends.reader))
        #expect(OwnedDescriptor(duplicating: -1)?.raw == nil)
    }

    @Test func relocatingMovesItAndLeavesNoSecondOne() throws {
        let ends = try pipeEnds()
        defer { close(ends.reader) }
        do {
            var writer = try owned(ends.writer)
            let moved = writer.relocate(above: 300)
            let raw = writer.raw
            #expect(moved)
            #expect(raw >= 300)
            #expect(isClosed(ends.reader) == false)
        }
        #expect(becomesClosed(ends.reader))
    }

    @Test func aStackClosesDownToADepthThenTheRest() throws {
        let outer = try pipeEnds()
        let inner = try pipeEnds()
        defer { close(outer.reader); close(inner.reader) }
        do {
            var stack = DescriptorStack()
            stack.push(try owned(outer.writer))
            stack.push(try owned(inner.writer))
            let (count, deepest) = (stack.count, stack[1])
            #expect(count == 2)
            #expect(deepest == inner.writer)
            stack.truncate(to: 1)
            #expect(becomesClosed(inner.reader))
            #expect(isClosed(outer.reader) == false)
        }
        #expect(becomesClosed(outer.reader))
    }
}
