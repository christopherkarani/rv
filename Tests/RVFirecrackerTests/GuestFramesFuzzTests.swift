import RVTestLaws
import Testing
@testable import RVFirecracker

/// Seeded fuzz over what a box's guest sends the host: an agent that broke
/// out of its user inside the VM writes any of it. The libFuzzer twin is
/// `Fuzz/GuestFrames` (docs/fuzzing.md); both hold the same properties, so
/// a crash file replays here through `violations(_:)`.
@Suite("Guest frames fuzz")
struct GuestFramesFuzzTests {
    private static let seeds: [[UInt8]] = [
        GuestWire.frame("R") + GuestWire.frame("O", Array("hello".utf8)) + GuestWire.frame("K", [0, 0, 0, 1])
            + GuestWire.frame("X", [0, 255]) + GuestWire.frame("Q", [7]),
        GuestWire.frame("X", Array("no".utf8)) + GuestWire.frame("Q", [127]),
        GuestWire.frame("F", Array("no".utf8)),
    ]
    private static let dictionary: [[UInt8]] = "ROXKQF".map { GuestWire.frame($0) } + [
        [0, 0, 0, 1], [0, 0, 0, 4], [0, 0x10, 0, 0], [0, 0x10, 0, 1], [0xff, 0xff, 0xff, 0xff],
    ]

    @Test func seedsKeepEveryProperty() {
        for seed in Self.seeds {
            #expect(GuestFrameProperties.violations(seed).isEmpty, "\(FuzzMutator.describe(seed))")
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func mutatedInputsKeepEveryProperty() throws {
        let budget = FuzzBudget.resolve(defaultSeed: 0x6E57_F4A3_0001, defaultIterations: 8_000)
        var random = SplitMix64(seed: budget.seed)
        var failures: [String] = []
        for _ in 0..<budget.iterations {
            let bytes = FuzzMutator.mutate(
                try #require(Self.seeds.randomElement(using: &random)), seeds: Self.seeds,
                dictionary: Self.dictionary, maxLength: 2_048, using: &random)
            let broken = GuestFrameProperties.violations(bytes)
            if broken.isEmpty == false { failures.append("\(broken) \(FuzzMutator.describe(bytes))") }
        }
        #expect(failures.isEmpty, "\(budget.failure(failures, "failures") ?? "")")
    }
}

/// Identical in Fuzz/GuestFrames/GuestFramesFuzz.swift.
enum GuestFrameProperties {
    /// Everything one command's connection makes of `bytes`, read `size`
    /// at a time.
    static func run(_ bytes: [UInt8], size: Int) -> (frames: [GuestFrame], error: GuestChannelError?, broken: [String]) {
        var decoder = GuestFrameDecoder()
        var state = GuestCommandState()
        var frames: [GuestFrame] = []
        var broken: [String] = []
        for start in stride(from: 0, to: bytes.count, by: size) {
            let chunk = bytes[start..<min(start + size, bytes.count)]
            decoder.feed(chunk)
            do {
                while let frame = try decoder.next() {
                    _ = state.send(3)
                    let before = state.phase
                    try state.take(frame)
                    if case .output = frame, before != .running { broken.append("output before the command ran") }
                    if before == .over { broken.append("a frame after the end") }
                    frames.append(frame)
                }
            } catch {
                return (frames, error, broken)
            }
            if decoder.held > GuestWire.maxPayload + 5 + size { broken.append("held \(decoder.held) bytes") }
            if (0...GuestWire.stdinWindow).contains(state.outstanding) == false { broken.append("window \(state.outstanding)") }
        }
        return (frames, nil, broken)
    }

    static func violations(_ bytes: [UInt8]) -> [String] {
        let whole = run(bytes, size: max(1, bytes.count))
        let split = run(bytes, size: 3)
        var broken = whole.broken + split.broken
        if whole.frames != split.frames || whole.error != split.error { broken.append("the split changed the frames") }
        return broken
    }
}
