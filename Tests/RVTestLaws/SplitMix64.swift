/// SplitMix64: tiny, seedable, the same sequence on every platform. The one
/// random number generator rv's tests use, so a seed printed by a failing
/// test replays anywhere (`Scripts/agent-rules.py one-test-rng`).
public struct SplitMix64: RandomNumberGenerator, Sendable {
    public private(set) var state: UInt64

    public init(seed: UInt64) {
        state = seed
    }

    /// Seeded by FNV-1a of `bytes`, so every choice a fuzz case makes beyond
    /// its bytes is a function of them. The libFuzzer harnesses under `Fuzz/`
    /// seed the same way, so a crash file replays in `swift test`.
    public init(fnv1aOf bytes: some Sequence<UInt8>) {
        var hash: UInt64 = 0xCBF2_9CE4_8422_2325
        for byte in bytes {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01B3
        }
        state = hash
    }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// `next() % bound`, or 0 when `bound` is 0 or 1. Kept modulo (not
    /// `Int.random(in:)`) because the libFuzzer twins draw the same way.
    public mutating func below(_ bound: Int) -> Int {
        bound <= 1 ? 0 : Int(next() % UInt64(bound))
    }
}
