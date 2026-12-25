import Foundation
import Testing

@testable import RVIsolation

@Suite("Who works in a box")
struct BoxRunNotesTests {
    @Test("a terminal is named as ps names it", arguments: [
        ("/dev/ttys004", "ttys004"), ("/dev/pts/4", "pts/4"), ("/dev/tty1", "tty1"), ("elsewhere", "elsewhere"),
    ])
    func terminal(path: String, name: String) {
        #expect(BoxRunNote.name(ofTerminal: path) == name)
    }

    @Test func aPipeIsNoTerminal() throws {
        let pipe = Pipe()
        #expect(BoxRunNote.terminal(pipe.fileHandleForReading.fileDescriptor) == nil)
    }
}
