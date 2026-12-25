import Foundation
import RVTestLaws
import Testing
@testable import RVSecrets

/// `SecretScrubber.Openings` skips positions no match can begin at. A skip
/// too many hands a real value to the agent, so every answer here must come
/// out as from `ReferenceSecretScrubber`, which skips nothing.
@Suite("SecretScrubber against its oracle")
struct SecretScrubberOracleTests {
    /// `RV_FUZZ_ITERATIONS` and `RV_FUZZ_SEED` widen it.
    @Test(.timeLimit(.minutes(2)))
    func generatedAnswersComeOutAsTheOracleSays() {
        let budget = FuzzBudget.resolve(defaultSeed: 0x5C20_BBE2, defaultIterations: 60)
        var random = SplitMix64(seed: budget.seed)
        var failures: [String] = []
        for _ in 0..<budget.iterations {
            let input = SecretScrubberCase(using: &random)
            if let difference = input.difference { failures.append("\(difference) \(input)") }
        }
        budget.expectNone(failures, "differences")
    }

    /// Every secret of one and two bytes that starts or continues an escape,
    /// and one of each longer length, in each spelling, cut at every byte.
    @Test func everySpellingComesOutTheSameCutAtEveryByte() {
        let secrets = ["a", "%", "\\", "+", " ", "u0", "%2", "\\u", "é", "a/b", "é/x", "😀", "a b\"c/\\\n+", " /\"long", "tok_9f8e7d6c5b4a"]
        for secret in secrets.map({ Array($0.utf8) }) {
            let pairs = [(needle: secret, replacement: Array("<>".utf8))]
            let scrubber = SecretScrubber(pairs, tripwires: [Array("Trip/".utf8)])
            let reference = ReferenceSecretScrubber(pairs, tripwires: [Array("Trip/".utf8)])
            var bodies = ReferenceSecretScrubber.base64Needles(secret) + ReferenceSecretScrubber.hexNeedles(secret)
            for pick in 0..<4 {
                for upper in [false, true] {
                    var body: [UInt8] = []
                    var offset = 0
                    let forms = ReferenceSecretScrubber.forms(secret)
                    while offset < forms.count {
                        let form = forms[offset][min(pick, forms[offset].count - 1)]
                        let text = String(decoding: form.bytes, as: UTF8.self)
                        body += form.caseless && upper == false ? Array(text.lowercased().utf8) : form.bytes
                        offset += form.consumes
                    }
                    bodies.append(body)
                }
            }
            for body in bodies.map({ Array("x".utf8) + $0 + $0 + Array("y%54rip\\/z".utf8) }) {
                for split in 0...body.count {
                    let chunks = [Array(body[..<split]), Array(body[split...])]
                    #expect(
                        SecretScrubberCase.difference(scrubber, reference, chunks: chunks) == nil,
                        "secret \(secret) body \(body) split at \(split)")
                }
            }
        }
    }

    /// The positions left to the matcher, counted: this is what the scrubber
    /// costs. Before, it ran at most bytes of an ordinary answer.
    @Test func ordinaryAnswersAreMostlySkipped() throws {
        let secret = Array("ghp_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789".utf8)
        let patterns = ([secret] + ReferenceSecretScrubber.base64Needles(secret) + ReferenceSecretScrubber.hexNeedles(secret))
            .map { SecretScrubber.Pattern(forms: SecretScrubber.forms($0), replacement: []) }
        let openings = try #require(SecretScrubber.Openings(patterns))
        let json = (0..<400).map {
            "{\"id\":\($0),\"path\":\"Sources/App/File\($0 * 7).swift\",\"text\":\"The quick brown fox, again and again\"}\n"
        }.joined()
        var random = SplitMix64(seed: 7)
        let hex = (0..<20_000).map { _ in Array("0123456789abcdef".utf8)[random.below(16)] }
        for (name, body) in [("json", Array(json.utf8)), ("hex", hex)] {
            var tried = 0
            var index = openings.next(in: body, from: 0)
            while index < body.count {
                tried += 1
                index = openings.next(in: body, from: index + 1)
            }
            #expect(tried * 50 < body.count, "\(name): \(tried) of \(body.count) positions tried")
        }
    }

    @Test func aMatchShorterThanThreeBytesTurnsSkippingOff() {
        let marker = Array("<>".utf8)
        for secret in ["a", "ab", "é"] {
            #expect(SecretScrubber([(Array(secret.utf8), marker)]).openings == nil, "\(secret)")
        }
        let longSecret = (needle: Array("long-enough".utf8), replacement: marker)
        #expect(SecretScrubber([longSecret]).openings != nil)
        #expect(SecretScrubber([longSecret, (Array("ab".utf8), marker)]).openings == nil)
        #expect(SecretScrubber([longSecret], tripwires: [Array("ab".utf8)]).openings == nil)
    }
}
