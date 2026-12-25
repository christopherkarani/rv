import Testing
@testable import RVFirecracker

@Suite("Guest frames")
struct GuestFramesTests {
    @Test func requestsTheGuestWouldRefuseAreRefusedHere() {
        func refused(_ change: (inout GuestRequest) -> Void) -> Bool {
            var request = GuestRequest(arguments: ["/bin/true"], environment: [], user: "rv")
            change(&request)
            do {
                _ = try request.encoded()
                return false
            } catch {
                return true
            }
        }
        #expect(refused { _ in } == false)
        #expect(refused { $0.arguments = [] })
        #expect(refused { $0.arguments = ["true"] })
        #expect(refused { $0.arguments.append("a\0b") })
        #expect(refused { $0.environment = ["A=\0"] })
        #expect(refused { $0.directory = "/\0" })
        #expect(refused { $0.user = "rv\0root" })
        #expect(refused { $0.arguments += Array(repeating: "x", count: GuestWire.maxWords) })
        #expect(refused { $0.environment = Array(repeating: "x", count: GuestWire.maxWords + 1) })
        #expect(refused { $0.arguments.append(String(repeating: "x", count: GuestWire.maxPayload + 1)) })
        #expect(refused { $0.arguments += Array(repeating: String(repeating: "x", count: GuestWire.maxPayload), count: 5) })
    }

    @Test func framesComeOutHoweverTheBytesArrive() throws {
        let sent: [GuestFrame] = [
            .running, .output(Array("hello".utf8)), .output([]), .errors([0, 255]), .taken(65536), .ended(143),
        ]
        let bytes = GuestWire.frame("R") + GuestWire.frame("O", Array("hello".utf8)) + GuestWire.frame("O")
            + GuestWire.frame("X", [0, 255]) + GuestWire.frame("K", [0, 1, 0, 0]) + GuestWire.frame("Q", [143])
        for size in 1...bytes.count {
            var decoder = GuestFrameDecoder()
            var got: [GuestFrame] = []
            for start in stride(from: 0, to: bytes.count, by: size) {
                decoder.feed(bytes[start..<min(start + size, bytes.count)])
                while let frame = try decoder.next() { got.append(frame) }
            }
            #expect(got == sent && decoder.held == 0)
        }
    }

    @Test func afterAnErrorNothingComesOut() {
        var decoder = GuestFrameDecoder()
        decoder.feed([0, 0, 0, 0, 0][...])
        #expect(throws: GuestChannelError.unknownFrame(0)) { try decoder.next() }
        decoder.feed(GuestWire.frame("Q", [0])[...])
        #expect(throws: GuestChannelError.unknownFrame(0)) { try decoder.next() }
        #expect(decoder.held == 0)
    }

    @Test func onlyWhatWasSentCanBeTaken() throws {
        var state = GuestCommandState()
        #expect(state.send(10) == 0)
        try state.take(.running)
        #expect(state.send(GuestWire.stdinWindow + 5) == GuestWire.stdinWindow)
        #expect(state.send(1) == 0)
        try state.take(.taken(100))
        #expect(state.send(500) == 100)
        #expect(throws: GuestChannelError.outOfPlace(UInt8(ascii: "K"))) {
            try state.take(.taken(GuestWire.stdinWindow + 1))
        }
    }
}
