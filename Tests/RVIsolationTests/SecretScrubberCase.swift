import RVTestLaws
@testable import RVSecrets

/// One generated scrubber input: secrets, tripwires, and four answers, each
/// cut into chunks. Answers are built from the spellings the matcher itself knows,
/// whole and damaged, so most positions are a match or nearly one.
struct SecretScrubberCase: CustomStringConvertible {
    typealias Reference = ReferenceSecretScrubber

    var needles: [[UInt8]] = []
    var tripwires: [[UInt8]] = []
    var answers: [[[UInt8]]] = []
    /// Whether a secret or tripwire may be one or two bytes long.
    private var short: Bool

    var description: String {
        "needles \(needles) tripwires \(tripwires) answers \(answers)"
    }

    /// Bytes that begin or continue an escape, an encoding, or a digit of one.
    private static let hostile = Array(#"%\+/"= u0123456789abcdefABCDEF-_"#.utf8) + [8, 9, 10, 12, 13, 0, 0x7F, 0x80, 0xC3, 0xFF]
    private static let scalars = ["é", "ß", "€", "😀", "\u{FEFF}", "%", "\\", "\"", "/", "+", " ", "\n"].map { Array($0.utf8) }

    init(using random: inout SplitMix64) {
        short = random.below(8) == 0
        for _ in 0..<(random.below(24) == 0 ? 4 + random.below(20) : 1 + random.below(3)) {
            needles.append(secret(using: &random))
        }
        if random.below(3) == 0 {
            tripwires.append(random.below(2) == 0 ? Array("SecretAccessKey".utf8) : secret(using: &random))
        }
        for _ in 0..<4 {
            var body: [UInt8] = []
            for _ in 0..<(1 + random.below(6)) { body += piece(using: &random) }
            answers.append(Self.cut(body, using: &random))
        }
    }

    /// A length from 1 byte up, over a wide, hostile, or two-letter alphabet;
    /// sometimes a neighbour of a secret already drawn.
    private func secret(using random: inout SplitMix64) -> [UInt8] {
        let least = short ? 1 : 3
        let count = [least + random.below(3), 4 + random.below(9), 13 + random.below(40)][random.below(3)]
        if needles.isEmpty == false, random.below(4) == 0 {
            let other = needles[random.below(needles.count)]
            return other.prefix(max(least, random.below(other.count)))
                + Self.bytes(random.below(4), kind: random.below(4), using: &random)
        }
        return Self.bytes(count, kind: random.below(4), using: &random)
    }

    private static func bytes(_ count: Int, kind: Int, using random: inout SplitMix64) -> [UInt8] {
        switch kind {
        case 0: (0..<count).map { _ in UInt8(truncatingIfNeeded: random.next()) }
        case 1: (0..<count).map { _ in hostile[random.below(hostile.count)] }
        case 2: (0..<count).map { _ in [97, 65][random.below(2)] }
        default: Array((0..<count).flatMap { _ in scalars[random.below(scalars.count)] }.prefix(count))
        }
    }

    private func piece(using random: inout SplitMix64) -> [UInt8] {
        let secret = needles[random.below(needles.count)]
        var piece: [UInt8]
        switch random.below(8) {
        case 0: return Self.bytes(random.below(12), kind: random.below(4), using: &random)
        case 1: piece = Self.spelled(tripwires.first ?? secret, using: &random)
        case 2, 3:
            let encoded = Reference.base64Needles(secret) + Reference.hexNeedles(secret)
            piece = encoded.isEmpty ? secret : encoded[random.below(encoded.count)]
            if random.below(2) == 0 { piece = Self.spelled(piece, using: &random) }
        default: piece = Self.spelled(secret, using: &random)
        }
        switch random.below(8) {
        case 0: piece.removeLast(random.below(piece.count))
        case 1: piece.removeFirst(random.below(piece.count))
        case 2: piece[random.below(piece.count)] = Self.hostile[random.below(Self.hostile.count)]
        case 3: piece[random.below(min(3, piece.count))] ^= 0x20
        case 4: piece.insert(Self.hostile[random.below(Self.hostile.count)], at: random.below(piece.count))
        default: break
        }
        return piece
    }

    /// `value` with each byte or scalar in a form drawn from all the matcher has.
    private static func spelled(_ value: [UInt8], using random: inout SplitMix64) -> [UInt8] {
        let forms = Reference.forms(value)
        let plain = random.below(3) == 0
        var out: [UInt8] = []
        var offset = 0
        while offset < forms.count {
            let form = forms[offset][plain ? 0 : random.below(forms[offset].count)]
            out += form.bytes.map { byte in
                guard form.caseless, random.below(2) == 0 else { return byte }
                return switch byte {
                case 65...90: byte + 32
                case 97...122: byte - 32
                default: byte
                }
            }
            offset += form.consumes
        }
        return out
    }

    private static func cut(_ body: [UInt8], using random: inout SplitMix64) -> [[UInt8]] {
        let most = [1, 3, 16, max(1, body.count)][random.below(4)]
        var chunks: [[UInt8]] = []
        var start = 0
        while start < body.count {
            let end = min(body.count, start + 1 + random.below(most))
            chunks.append(Array(body[start..<end]))
            start = end
        }
        return chunks
    }

    /// Where the scrubber and the oracle part, or nil. Every call's output is
    /// compared, not only the sum, so what is held back must agree too.
    var difference: String? {
        let pairs = needles.enumerated().map { (needle: $1, replacement: Array("<\($0)>".utf8)) }
        let scrubber = SecretScrubber(pairs, tripwires: tripwires)
        let reference = Reference(pairs, tripwires: tripwires)
        return answers.lazy.compactMap { Self.difference(scrubber, reference, chunks: $0) }.first
    }

    static func difference(_ scrubber: SecretScrubber, _ reference: Reference, chunks: [[UInt8]]) -> String? {
        var scrubber = scrubber
        var reference = reference
        for (index, chunk) in chunks.enumerated() {
            let (output, expected) = (scrubber.process(chunk), reference.process(chunk))
            guard output == expected, scrubber.tripped == reference.tripped else {
                return "chunk \(index): \(output), not \(expected)"
            }
        }
        let (output, expected) = (scrubber.finish(), reference.finish())
        return output == expected && scrubber.tripped == reference.tripped ? nil : "finish: \(output), not \(expected)"
    }
}
