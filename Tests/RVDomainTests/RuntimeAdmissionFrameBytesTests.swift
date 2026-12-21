import Foundation
import Testing
import RVDomain

// The length prefix is now built and read byte by byte instead of through raw
// pointers. The wire layout must not move: 4 bytes, big-endian, then the body.
@Suite("RuntimeAdmission frame bytes")
struct RuntimeAdmissionFrameBytesTests {
    @Test func encodeFrameWritesBigEndianLength() throws {
        let body = Data(repeating: 0x41, count: 0x0102)
        let frame = try RuntimeAdmissionCodec.encodeFrame(body: body).get()
        #expect(Array(frame.prefix(4)) == [0x00, 0x00, 0x01, 0x02])
        #expect(frame.dropFirst(4) == body)
    }

    @Test func takeFrameReadsBigEndianLengthAtAnyOffset() throws {
        // Two frames back to back: the second is read after `removeFirst`
        // has moved the Data's start index, which a raw load used to rely on.
        let first = Data("{\"a\":1}".utf8)
        let second = Data(repeating: 0x7A, count: 300)
        var buffer = try RuntimeAdmissionCodec.encodeFrame(body: first).get()
        buffer.append(try RuntimeAdmissionCodec.encodeFrame(body: second).get())
        #expect(try RuntimeAdmissionCodec.takeFrame(from: &buffer)?.get() == first)
        #expect(try RuntimeAdmissionCodec.takeFrame(from: &buffer)?.get() == second)
        #expect(buffer.isEmpty)
    }

    @Test func takeFrameLengthEdges() {
        var partial = Data([0x00, 0x00, 0x00])
        #expect(RuntimeAdmissionCodec.takeFrame(from: &partial) == nil)

        var zero = Data([0x00, 0x00, 0x00, 0x00, 0x99])
        #expect(RuntimeAdmissionCodec.takeFrame(from: &zero) == .failure(.malformed))
        #expect(zero == Data([0x99]))

        // 0xFF in the top byte: a little-endian read would see a small length.
        var huge = Data([0xFF, 0x00, 0x00, 0x01, 0x41])
        #expect(RuntimeAdmissionCodec.takeFrame(from: &huge) == .failure(.oversized))
        #expect(huge.isEmpty)

        var short = Data([0x00, 0x00, 0x00, 0x05, 0x41])
        #expect(RuntimeAdmissionCodec.takeFrame(from: &short) == nil)
        #expect(short.count == 5)
    }
}
