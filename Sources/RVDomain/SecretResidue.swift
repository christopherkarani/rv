import Foundation

/// The second check on a command that has already been redacted
/// (`DecisionRedaction.command`), before it leaves the machine as judge
/// training data: does anything in it still look like a key? A row it
/// doubts is dropped whole, never sent.
///
/// It is written apart from `CommandLineRedaction` on purpose, and it is
/// harsher: it reads the whole text rather than shell tokens, takes
/// shorter random strings, any long letters-and-digits run, any
/// secret-named assignment whose value is not the placeholder, and any
/// long base64 blob. Dropping a harmless row costs one training example;
/// sending a key is the failure it guards against.
public enum SecretResidue {
    public static func mayHoldSecret(_ redactedCommand: String) -> Bool {
        let text = redactedCommand.replacingOccurrences(of: ReviewSanitizer.redactedPlaceholder, with: " ")
        if text.contains("PRIVATE KEY") || text.contains("BEGIN OPENSSH") || text.contains("BEGIN PGP") {
            return true
        }
        return hasSecretAssignment(text) || hasRandomRun(text) || hasBase64Blob(text)
    }

    /// Names whose value is a secret, matched at the end of a name
    /// (`DB_PASSWORD`, `"apiKey"`, `client-secret`).
    static let secretNameEndings = [
        "password", "passwd", "passphrase", "secret", "token", "apikey", "api_key", "api-key",
        "accesskey", "access_key", "privatekey", "private_key", "credential", "credentials",
    ]

    /// `name=value`, `name: value`, `"name":"value"` with a secret's name
    /// and a value of four or more characters that is not the placeholder.
    static func hasSecretAssignment(_ text: String) -> Bool {
        let lower = Array(text.lowercased())
        for ending in secretNameEndings {
            let needle = Array(ending)
            var start = 0
            while start + needle.count <= lower.count {
                guard Array(lower[start..<start + needle.count]) == needle else {
                    start += 1
                    continue
                }
                var cursor = start + needle.count
                start += 1
                while cursor < lower.count, lower[cursor] == "\"" || lower[cursor] == "'" { cursor += 1 }
                guard cursor < lower.count, lower[cursor] == "=" || lower[cursor] == ":" else { continue }
                cursor += 1
                while cursor < lower.count, " \"'".contains(lower[cursor]) { cursor += 1 }
                var valueLength = 0
                while cursor < lower.count, lower[cursor].isWhitespace == false, "\"'&;,}".contains(lower[cursor]) == false {
                    valueLength += 1
                    cursor += 1
                }
                if valueLength >= 4 { return true }
            }
        }
        return false
    }

    /// A run of letters and digits (split on everything else) that is 16+
    /// long, mixes letters and digits, and is varied enough to be random.
    /// A 40- or 64-long hex run (a git commit, a SHA-256 digest) is kept.
    static func hasRandomRun(_ text: String) -> Bool {
        var run: [Character] = []
        func check() -> Bool {
            defer { run.removeAll(keepingCapacity: true) }
            guard run.count >= 16,
                  run.contains(where: \.isNumber), run.contains(where: \.isLetter)
            else { return false }
            if run.allSatisfy(\.isHexDigit) {
                return RandomKeyShape.keptHexLengths.contains(run.count) == false
            }
            if run.count >= 24 { return true }
            return RandomKeyShape.shannonEntropy(run) >= 3.3
        }
        for character in text {
            if character.isASCII, character.isLetter || character.isNumber {
                run.append(character)
            } else if check() {
                return true
            }
        }
        return check()
    }

    /// 40+ characters of the base64 alphabet holding `+` or `=` and both
    /// letters and digits (a path has neither `+` nor `=`).
    static func hasBase64Blob(_ text: String) -> Bool {
        for token in text.split(whereSeparator: { $0.isWhitespace || "\"'".contains($0) }) {
            guard token.count >= 40,
                  token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+/=".contains($0)) }),
                  token.contains(where: { "+=".contains($0) }),
                  token.contains(where: \.isNumber), token.contains(where: \.isLetter)
            else { continue }
            return true
        }
        return false
    }
}
