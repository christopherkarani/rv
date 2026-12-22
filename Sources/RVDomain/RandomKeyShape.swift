import Foundation

/// Whether a run of ASCII letters and digits is shaped like a random key
/// rather than a word, identifier, hash or version. `CommandLineRedaction`
/// hides such runs when no known prefix named them.
///
/// A key is random: mixed case with digits, about as varied as random text
/// of its length, and without the capitalised words an identifier is made
/// of (`ServiceRuntimeAnalyticsTests2`). Hex is read apart: a 40-long run
/// (a git commit) and a 64-long run (a SHA-256 digest) stay readable, any
/// other hex run of 32 or more with letters and digits is a key.
///
/// It misses a few random strings (about 1 in 50 at 24 characters, 1 in
/// 160 at 32, 1 in 800 at 40), mostly ones that happen to spell word-like
/// runs.
/// `SecretResidue` is the second check behind it.
public enum RandomKeyShape {
    /// Shortest mixed-case run read as a key.
    public static let minimumLength = 20
    /// Shortest hex run read as a key.
    public static let minimumHexLength = 32
    /// Hex lengths kept readable: a git commit and a SHA-256 digest.
    public static let keptHexLengths: Set<Int> = [40, 64]

    public static func looksLikeKey(_ run: String) -> Bool {
        let characters = Array(run)
        guard characters.count >= minimumLength,
              characters.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { return false }
        if characters.allSatisfy(\.isHexDigit) {
            return looksLikeHexKey(characters)
        }
        return looksRandom(characters)
    }

    static func looksLikeHexKey(_ characters: [Character]) -> Bool {
        guard characters.count >= minimumHexLength, keptHexLengths.contains(characters.count) == false else {
            return false
        }
        return characters.contains(where: \.isNumber) && characters.contains(where: \.isLetter)
    }

    static func looksRandom(_ characters: [Character]) -> Bool {
        guard characters.contains(where: \.isUppercase),
              characters.contains(where: \.isLowercase),
              characters.contains(where: \.isNumber)
        else { return false }
        let length = Double(characters.count)
        guard shannonEntropy(characters) >= 0.72 * log2(length) else { return false }
        return wordLikeFraction(characters) < 0.55
    }

    /// Bits per character.
    static func shannonEntropy(_ characters: [Character]) -> Double {
        var counts: [Character: Int] = [:]
        for character in characters { counts[character, default: 0] += 1 }
        let total = Double(characters.count)
        return counts.values.reduce(0) { sum, count in
            let share = Double(count) / total
            return sum - share * log2(share)
        }
    }

    /// The share of characters inside word-like runs: an optional capital
    /// and then three or more lowercase letters that read like a word
    /// (`Runtime`, `tests`), not like random letters (`kqhxwx`).
    static func wordLikeFraction(_ characters: [Character]) -> Double {
        var covered = 0
        var index = 0
        while index < characters.count {
            var cursor = index
            if characters[cursor].isUppercase { cursor += 1 }
            var lower = cursor
            while lower < characters.count, characters[lower].isLowercase { lower += 1 }
            if lower - cursor >= 3, readsLikeWord(characters[index..<lower]) {
                covered += lower - index
                index = lower
            } else {
                index += 1
            }
        }
        return Double(covered) / Double(characters.count)
    }

    static let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y"]

    /// A run with a vowel and never four consonants in a row: words do
    /// that, random letters mostly do not.
    static func readsLikeWord(_ run: ArraySlice<Character>) -> Bool {
        var hasVowel = false
        var consonants = 0
        for character in run.map({ Character($0.lowercased()) }) {
            if vowels.contains(character) {
                hasVowel = true
                consonants = 0
            } else {
                consonants += 1
                if consonants >= 4 { return false }
            }
        }
        return hasVowel
    }
}
