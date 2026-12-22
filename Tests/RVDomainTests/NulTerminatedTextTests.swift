import RVDomain
import Testing

struct NulTerminatedTextTests {
    @Test func stopsAtTheFirstNUL() {
        let buffer: [CChar] = [0x2F, 0x74, 0x6D, 0x70, 0, 0x78, 0]
        #expect(String(nulTerminated: buffer) == "/tmp")
    }

    @Test func takesEveryByteWithoutANUL() {
        let buffer: [CChar] = [0x72, 0x76, 0x64]
        #expect(String(nulTerminated: buffer) == "rvd")
    }

    @Test func emptyBeforeALeadingNUL() {
        #expect(String(nulTerminated: [CChar](repeating: 0, count: 8)) == "")
    }

    @Test func repairsInvalidUTF8() {
        let buffer: [CChar] = [0x61, CChar(bitPattern: 0xFF), 0x62, 0]
        #expect(String(nulTerminated: buffer) == "a\u{FFFD}b")
    }
}
