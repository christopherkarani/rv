import RVTestLaws
import Testing

/// The shared property kit in Tests/RVTestLaws: the generator replays, the
/// shrinker finds a smallest failure, and the fuzz mutator keeps its caps.
@Suite struct PropertyKitTests {
    /// SplitMix64 reference outputs for seed 0 (Steele, Lea, Flood 2014):
    /// a seed printed on one platform replays on every other.
    @Test func splitMixMatchesTheReferenceSequence() {
        var random = SplitMix64(seed: 0)
        #expect([random.next(), random.next(), random.next()]
            == [0xE220_A839_7B1D_CDAF, 0x6E78_9E6A_A1B9_65F4, 0x06C4_5D18_8009_454F])
    }

    /// FNV-1a seeding matches the libFuzzer twins (Fuzz/ProcFS,
    /// Fuzz/SecretRewrite): offset basis for no bytes, the published
    /// FNV-1a 64 value for "a".
    @Test func fnvSeedMatchesFNV1a() {
        #expect(SplitMix64(fnv1aOf: []).state == 0xCBF2_9CE4_8422_2325)
        #expect(SplitMix64(fnv1aOf: Array("a".utf8)).state == 0xAF63_DC4C_8601_EC8C)
    }

    @Test func fuzzFailureFilesAreNamedAfterTheTest() {
        let budget = FuzzBudget(seed: 7, iterations: 1)
        #expect(budget.attachment(["x"], testID: nil).name == "fuzz-seed-7.txt")
        #expect(budget.attachment(["x"], testID: "M.S/f()/F.swift:1:2").name == "M_S-f__-seed-7.txt")
    }

    @Test func sameSeedSameValues() {
        let gen = Gen.int(in: -50...50).array(count: 0...10)
        #expect(gen.samples(20, seed: 9) == gen.samples(20, seed: 9))
        #expect(gen.samples(20, seed: 9) != gen.samples(20, seed: 10))
    }

    @Test func aPassingPropertyHasNoCounterexample() {
        let found = Property.counterexample(Gen.int(in: 0...1_000).array(count: 0...20), seed: 1, shrink: Shrink.array) {
            $0.sorted() == $0.sorted().sorted()
        }
        #expect(found == nil)
    }

    /// "No element is 7 or more" fails; the smallest failing array is one
    /// element, 7.
    @Test func shrinkingFindsTheSmallestFailure() throws {
        let found = try #require(
            Property.counterexample(
                Gen.int(in: 0...100).array(count: 0...30), seed: 3,
                shrink: { Shrink.array($0, element: Shrink.int) }
            ) { xs in xs.allSatisfy { $0 < 7 } }
        )
        #expect(found.value == [7])
        #expect(found.original.count >= found.value.count)
    }

    @Test func intShrinksTowardZero() {
        #expect(Shrink.int(0) == [])
        #expect(Shrink.int(10) == [0, 5, 9])
        #expect(Shrink.int(-3) == [0, -1, -2])
        #expect(Shrink.int(1) == [0])
    }

    @Test func mutatorKeepsItsLengthCap() {
        var random = SplitMix64(seed: 42)
        let seeds: [[UInt8]] = [Array("git status".utf8), Array("rm -rf /".utf8)]
        for _ in 0..<500 {
            let input = seeds[random.below(seeds.count)]
            let out = FuzzMutator.mutate(input, seeds: seeds, dictionary: [Array("&&".utf8)], maxLength: 12, using: &random)
            #expect(out.count <= 12)
        }
    }
}
