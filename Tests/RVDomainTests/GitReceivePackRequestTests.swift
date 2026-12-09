import Testing

@testable import RVDomain

/// Plan piece 4.0: the receive-pack reader.
@Suite("Git receive-pack request reader")
struct GitReceivePackRequestTests {
    static let a = String(repeating: "a", count: 40)
    static let b = String(repeating: "b", count: 40)
    static let zero = String(repeating: "0", count: 40)

    /// Captured from `git push` (git 2.43) against a capture server: a tag
    /// delete plus a new branch, with a push option, then the pack header.
    static let capturedTagDeleteAndBranch = hex(
        "3030623034323339396438353535616136616239393639386465323762346463393732666666336236373139203030303030303030303030303030303030303030303030303030303030303030303030303030303020726566732f746167732f763100207265706f72742d73746174757320736964652d62616e642d36346b20707573682d6f7074696f6e73206f626a6563742d666f726d61743d73686131206167656e743d6769742f322e34332e303030363830303030303030303030303030303030303030303030303030303030303030303030303030303030206535353936393636363935613465313938353933356136623066643438353438306264336132336520726566732f68656164732f66656174757265303030303030306263692e736b6970303030305041434b0000000200000001"
    )

    /// Captured from `git push origin :refs/heads/main`: a delete, no pack.
    static let capturedMainDelete = hex(
        "3030613634323339396438353535616136616239393639386465323762346463393732666666336236373139203030303030303030303030303030303030303030303030303030303030303030303030303030303020726566732f68656164732f6d61696e00207265706f72742d73746174757320736964652d62616e642d36346b206f626a6563742d666f726d61743d73686131206167656e743d6769742f322e34332e3030303030"
    )

    static func hex(_ text: String) -> [UInt8] {
        var bytes: [UInt8] = []
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            bytes.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        return bytes
    }

    static func pkt(_ text: String) -> [UInt8] { GitReceivePackReply.pktLine(Array(text.utf8)) }

    static func body(_ lines: [String], caps: String = "report-status side-band-64k", pack: Bool = true) -> [UInt8] {
        var out: [UInt8] = []
        for (index, line) in lines.enumerated() {
            out += pkt(index == 0 ? line + "\0 " + caps + "\n" : line + "\n")
        }
        out += Array("0000".utf8)
        if pack { out += Array("PACK".utf8) + [0, 0, 0, 2, 0, 0, 0, 1, 0x9C, 0xFF] }
        return out
    }

    @Test func readsCapturedPush() throws {
        let request = try GitReceivePackRequest.parse(Self.capturedTagDeleteAndBranch).get()
        #expect(request.updates.count == 2)
        #expect(request.updates[0].ref == "refs/tags/v1")
        #expect(request.updates[0].kind == .delete)
        #expect(request.updates[0].tag == "v1")
        #expect(request.updates[1].ref == "refs/heads/feature")
        #expect(request.updates[1].kind == .create)
        #expect(request.updates[1].branch == "feature")
        #expect(request.pushOptions == ["ci.skip"])
        #expect(request.reportsStatus && request.usesSideBand)
        #expect(request.capabilities.contains("object-format=sha1"))
    }

    @Test func readsCapturedDelete() throws {
        let request = try GitReceivePackRequest.parse(Self.capturedMainDelete).get()
        #expect(request.updates == [
            GitRefUpdate(
                old: GitObjectName("42399d8555aa6ab99698de27b4dc972fff3b6719")!, new: GitObjectName(Self.zero)!,
                ref: "refs/heads/main"),
        ])
    }

    @Test func updateIsNeitherCreateNorDelete() throws {
        let request = try GitReceivePackRequest.parse(Self.body(["\(Self.a) \(Self.b) refs/heads/main"])).get()
        #expect(request.updates.first?.kind == .update)
        #expect(request.updates.first?.old.short == "aaaaaaaaaaaa")
    }

    @Test func readsSHA256Names() throws {
        let a = String(repeating: "a", count: 64), b = String(repeating: "1", count: 64)
        let request = try GitReceivePackRequest.parse(Self.body(["\(a) \(b) refs/heads/x"])).get()
        #expect(request.updates.first?.new.hex == b)
    }

    @Test func refusesMixedHashLengths() {
        let a = String(repeating: "a", count: 64)
        #expect(GitReceivePackRequest.parse(Self.body(["\(a) \(Self.b) refs/heads/x"])) == .failure(.badCommand))
    }

    @Test func skipsShallowLinesBeforeCommands() throws {
        var body = Self.pkt("shallow \(Self.a)\n")
        body += Self.body(["\(Self.a) \(Self.b) refs/heads/x"])
        let request = try GitReceivePackRequest.parse(body).get()
        #expect(request.updates.count == 1)
        #expect(request.capabilities.contains("report-status"))
    }

    @Test func readsCommandsInsideAPushCertificate() throws {
        var body = Self.pkt("push-cert\0 report-status push-cert=1234\n")
        for line in ["certificate version 0.1", "pusher A <a@b> 1 +0000", "pushee https://github.com/o/r", "nonce 1", ""] {
            body += Self.pkt(line + "\n")
        }
        body += Self.pkt("\(Self.a) \(Self.b) refs/heads/main\n")
        body += Self.pkt("-----BEGIN PGP SIGNATURE-----\n") + Self.pkt("xyz\n") + Self.pkt("push-cert-end\n")
        body += Array("0000".utf8)
        let request = try GitReceivePackRequest.parse(body).get()
        #expect(request.signed)
        #expect(request.updates.map(\.ref) == ["refs/heads/main"])
    }

    @Test(arguments: [
        ("", GitReceivePackRequest.Failure.truncated),
        ("00", .truncated),
        ("zzzz", .badLength),
        ("0003", .badLength),
        ("0000", .noCommands),
        ("0009hello", .badCommand),
        ("0050abc", .truncated),
    ])
    func refusesMalformedBodies(text: String, failure: GitReceivePackRequest.Failure) {
        #expect(GitReceivePackRequest.parse(Array(text.utf8)) == .failure(failure))
    }

    @Test func refusesGzip() {
        #expect(GitReceivePackRequest.parse([0x1F, 0x8B, 8, 0]) == .failure(.encoded))
    }

    @Test(arguments: ["refs/heads/a..b", "refs/heads/x.lock", "heads/main", "refs/heads/", "refs/heads/a b", "refs/heads/.x"])
    func refusesBadRefNames(ref: String) {
        #expect(GitReceivePackRequest.parse(Self.body(["\(Self.a) \(Self.b) \(ref)"])) == .failure(.badCommand))
    }

    @Test func refusesZeroToZero() {
        #expect(GitReceivePackRequest.parse(Self.body(["\(Self.zero) \(Self.zero) refs/heads/x"])) == .failure(.badCommand))
    }

    @Test func boundsTheCommandCount() {
        let lines = (0...GitReceivePackRequest.maximumUpdates).map { "\(Self.a) \(Self.b) refs/heads/b\($0)" }
        #expect(GitReceivePackRequest.parse(Self.body(lines)) == .failure(.tooLarge))
    }

    @Test func boundsTheBytesRead() {
        // A command section that never flushes within the limit.
        var body: [UInt8] = []
        while body.count <= GitReceivePackRequest.maximumCommandBytes {
            body += Self.pkt("shallow \(Self.a)\n")
        }
        #expect(GitReceivePackRequest.parse(body) == .failure(.tooLarge))
    }

    /// Random and mutated inputs never trap and never read past the bound.
    @Test func survivesMutatedInputs() {
        var generator = SplitMix(seed: 0x5EED)
        let seeds = [Self.capturedTagDeleteAndBranch, Self.capturedMainDelete]
        for round in 0..<3000 {
            var bytes = seeds[round % seeds.count]
            for _ in 0..<(1 + Int(generator.next() % 6)) {
                let position = Int(generator.next() % UInt64(bytes.count))
                switch generator.next() % 3 {
                case 0: bytes[position] = UInt8(truncatingIfNeeded: generator.next())
                case 1: bytes.remove(at: position)
                default: bytes.insert(UInt8(truncatingIfNeeded: generator.next()), at: position)
                }
                if bytes.isEmpty { break }
            }
            if case .success(let request) = GitReceivePackRequest.parse(bytes) {
                #expect(request.updates.isEmpty == false)
            }
        }
    }

    // MARK: reply (4.3)

    @Test func rejectionSpeaksGitsProtocol() throws {
        let request = try GitReceivePackRequest.parse(Self.capturedMainDelete).get()
        let reply = GitReceivePackReply.rejection(
            of: request, reason: "rv: not approved yet", messages: ["waiting for your OK to push main"])
        let text = String(decoding: reply, as: UTF8.self)
        // Band 2 carries the message git prints as `remote: rv: ...`.
        #expect(reply.starts(with: Array("002a\u{02}rv: waiting for your OK to push main\n".utf8)))
        // Band 1 carries the report: unpack ok, then ng for the ref.
        #expect(text.contains("unpack ok\n"))
        #expect(text.contains("ng refs/heads/main rv: not approved yet\n"))
        #expect(text.hasSuffix("0000"))
    }

    @Test func rejectionWithoutSideBandIsThePlainReport() {
        let request = GitReceivePackRequest(
            updates: [GitRefUpdate(old: GitObjectName(Self.a)!, new: GitObjectName(Self.b)!, ref: "refs/heads/main")],
            capabilities: ["report-status"])
        let reply = GitReceivePackReply.rejection(of: request, reason: "no\u{1B}[31m", messages: ["ignored"])
        #expect(String(decoding: reply, as: UTF8.self) == "000eunpack ok\n001eng refs/heads/main no[31m\n0000")
    }

    @Test func rejectionRoundTripsThroughTheReader() throws {
        let request = try GitReceivePackRequest.parse(Self.capturedMainDelete).get()
        let reply = GitReceivePackReply.rejection(of: request, reason: "x", messages: ["a", "b"])
        var reader = PktLineReader(bytes: reply, limit: reply.count)
        var bands: [UInt8] = []
        while case .success(.data(let payload)) = reader.next() { bands.append(payload[0]) }
        #expect(bands == [2, 2, 1])
    }
}

/// Deterministic generator for the fuzz-style tests.
struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
