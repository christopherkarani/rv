import Foundation

// Deterministic, seeded byte mutator and run budget for the in-suite fuzz
// properties (RVCorpusTests, RVIsolationTests, RVMCPTests). The libFuzzer
// harnesses under Fuzz/ do not use it: libFuzzer mutates for them. See
// docs/fuzzing.md. Each fuzzing test target keeps a three-line
// `FuzzBudget.expectNone` (it needs `import Testing`, which this target
// does not take).

/// Seed and iteration count, overridable for longer local runs:
/// `RV_FUZZ_SEED=7 RV_FUZZ_ITERATIONS=200000 swift test --filter Fuzz`.
public struct FuzzBudget: Sendable {
    public var seed: UInt64
    public var iterations: Int

    public init(seed: UInt64, iterations: Int) {
        self.seed = seed
        self.iterations = iterations
    }

    public static func resolve(defaultSeed: UInt64, defaultIterations: Int) -> FuzzBudget {
        let environment = ProcessInfo.processInfo.environment
        let seed = environment["RV_FUZZ_SEED"].flatMap { UInt64($0) } ?? defaultSeed
        let iterations = environment["RV_FUZZ_ITERATIONS"].flatMap { Int($0) } ?? defaultIterations
        return FuzzBudget(seed: seed, iterations: max(1, iterations))
    }

    /// The failure message for `found` inputs, or nil when there are none.
    public func failure(_ found: [String], _ what: String, shown: Int = 3) -> String? {
        found.isEmpty ? nil : "seed \(seed): \(found.count) \(what), first \(found.prefix(shown))"
    }

    /// Attachment name and body for every failing input, so CI keeps them
    /// (`swift test --attachments-path`) and no rerun is needed. `testID`
    /// is `Test.current?.id` rendered as a string.
    public func attachment(_ found: [String], testID: String?) -> (name: String, body: String) {
        // "Module.Suite/function()/File.swift:1:2" without the source location.
        let parts = testID?.split(separator: "/") ?? []
        let id = parts.isEmpty ? "fuzz" : (parts.count > 1 ? parts.dropLast() : parts).joined(separator: "-")
        let test = String(id.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" })
        return ("\(test)-seed-\(seed).txt", found.joined(separator: "\n") + "\n")
    }
}

public enum FuzzMutator {
    /// Bytes libFuzzer-style mutators favour: boundaries, separators, length
    /// extremes.
    public static let interestingBytes: [UInt8] = [0x00, 0x01, 0x09, 0x0A, 0x0D, 0x20, 0x7F, 0x80, 0xFE, 0xFF]

    /// One to four stacked mutations of `input`, drawn from `dictionary`
    /// and `seeds` (for splicing), capped at `maxLength` bytes.
    public static func mutate(
        _ input: [UInt8],
        seeds: [[UInt8]],
        dictionary: [[UInt8]],
        maxLength: Int,
        using random: inout SplitMix64
    ) -> [UInt8] {
        var bytes = input
        for _ in 0..<Int.random(in: 1...4, using: &random) {
            bytes = mutateOnce(bytes, seeds: seeds, dictionary: dictionary, using: &random)
        }
        return bytes.count > maxLength ? Array(bytes.prefix(maxLength)) : bytes
    }

    private static func mutateOnce(
        _ input: [UInt8],
        seeds: [[UInt8]],
        dictionary: [[UInt8]],
        using random: inout SplitMix64
    ) -> [UInt8] {
        var bytes = input
        let position = { (count: Int, random: inout SplitMix64) -> Int in
            count == 0 ? 0 : Int.random(in: 0..<count, using: &random)
        }
        switch Int.random(in: 0..<9, using: &random) {
        case 0 where bytes.isEmpty == false:
            let index = position(bytes.count, &random)
            bytes[index] ^= UInt8(1) << UInt8.random(in: 0..<8, using: &random)
        case 1 where bytes.isEmpty == false:
            bytes[position(bytes.count, &random)] = UInt8.random(in: 0...255, using: &random)
        case 2 where bytes.isEmpty == false:
            bytes[position(bytes.count, &random)] = interestingBytes.randomElement(using: &random)!
        case 3 where dictionary.isEmpty == false:
            let token = dictionary.randomElement(using: &random)!
            bytes.insert(contentsOf: token, at: position(bytes.count + 1, &random))
        case 4 where bytes.isEmpty == false:
            let start = position(bytes.count, &random)
            let end = min(bytes.count, start + Int.random(in: 1...16, using: &random))
            bytes.removeSubrange(start..<end)
        case 5 where bytes.isEmpty == false:
            let start = position(bytes.count, &random)
            let end = min(bytes.count, start + Int.random(in: 1...32, using: &random))
            bytes.insert(contentsOf: bytes[start..<end], at: position(bytes.count + 1, &random))
        case 6 where bytes.isEmpty == false:
            bytes = Array(bytes.prefix(position(bytes.count, &random)))
        case 7 where seeds.isEmpty == false:
            let other = seeds.randomElement(using: &random)!
            let cut = position(bytes.count + 1, &random)
            let otherCut = position(other.count + 1, &random)
            bytes = Array(bytes.prefix(cut)) + other.dropFirst(otherCut)
        case 8 where bytes.count >= 2:
            // Big-endian 16-bit field set to an extreme: length prefixes.
            let index = position(bytes.count - 1, &random)
            let value: UInt16 = [0x0000, 0x0001, 0x7FFF, 0x8000, 0xFFFF].randomElement(using: &random)!
            bytes[index] = UInt8(value >> 8)
            bytes[index + 1] = UInt8(value & 0xFF)
        default:
            bytes.append(interestingBytes.randomElement(using: &random)!)
        }
        return bytes
    }

    /// Printable rendering for a failure message: enough to replay.
    public static func describe(_ bytes: [UInt8]) -> String {
        "base64:" + Data(bytes).base64EncodedString()
    }
}
