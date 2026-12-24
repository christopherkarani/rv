import Foundation

/// What a line of a known secret file (`.env`, `.npmrc`, `credentials`)
/// gives away when a command prints it.
///
/// Whatever stands there counts, unless rv can tell it gives nothing away:
/// `PORT=3000`, `NODE_ENV=development`, `APP_URL=http://localhost:3000`, an
/// empty value, a reference (`${NPM_TOKEN}`) or a template's placeholder.
/// So a search for `PORT` runs in a folder with a `.env`, and one that
/// prints a key does not.
package enum SecretFileLine {
    /// The values on `line` that must not reach a screen, as written.
    package static func values(in line: String) -> [String] {
        var text = Substring(line.trimmingCharacters(in: .whitespacesAndNewlines))
        guard text.isEmpty == false, text.hasPrefix("-----BEGIN") == false, text.hasPrefix("-----END") == false
        else { return [] }
        // A key someone commented out is still a key.
        let isComment = text.hasPrefix("#") || text.hasPrefix(";")
        if isComment { text = text.drop { "#; \t".contains($0) } }
        if let pairs = pairs(in: text) {
            return pairs.compactMap { givesNothingAway($0.value, named: $0.name) ? nil : $0.value }
        }
        let words = text.split { " \t,{}[]\"'".contains($0) }.map(String.init)
        if isComment { return words.filter { $0.count > 7 && isPlain($0) == false } }
        return words.allSatisfy(isPlain) ? [] : [String(text)]
    }

    /// Whether `printed` shows one of `values`, or enough of it to matter.
    package static func shows(_ values: [String], in printed: String) -> Bool {
        values.contains { value in
            printed.contains(value) || printed.split { " \t=:\"',".contains($0) }.contains {
                $0.count > 7 && value.contains($0) && isPlain(String($0)) == false
            }
        }
    }

    // MARK: Names and values

    /// `NAME=value`, `name: value`, `"name": "value"`, and the pairs of a
    /// `.netrc` line. Nil when the line holds none.
    private static func pairs(in text: Substring) -> [(name: String, value: String)]? {
        let words = text.split { $0 == " " || $0 == "\t" }.map(String.init)
        if let first = words.first, ["machine", "default", "login", "account", "password"].contains(first) {
            return zip(words, words.dropFirst()).filter { ["account", "password"].contains($0.0) }
        }
        let body = text.hasPrefix("export ") ? text.dropFirst(7) : text
        for separator: Character in ["=", ":"] {
            guard let cut = body.firstIndex(of: separator) else { continue }
            let name = body[..<cut].trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
            let rest = body[body.index(after: cut)...]
            // `https://…` alone is no pair.
            if name.isEmpty || name.contains(" ") || (separator == ":" && rest.hasPrefix("//")) { continue }
            return [(name, unquoted(rest))]
        }
        return nil
    }

    private static func unquoted(_ written: Substring) -> String {
        let value = written.trimmingCharacters(in: CharacterSet(charactersIn: " \t,;"))
        guard let quote = value.first, "\"'`".contains(quote) else {
            // `KEY=value # what it is for`
            return value.components(separatedBy: " #")[0].trimmingCharacters(in: .whitespaces)
        }
        return String(value.dropFirst().prefix { $0 != quote })
    }

    private static func givesNothingAway(_ value: String, named name: String) -> Bool {
        let lowered = value.lowercased()
        if value.isEmpty || isReference(value) || settings.contains(lowered) { return true }
        guard isPlain(value) else { return false }
        return namesSecret(name) == false || isPlaceholder(lowered)
    }

    /// `${NPM_TOKEN}`, `$HOME/x`, `op://vault/item`, rv's own stand-in.
    private static func isReference(_ value: String) -> Bool {
        value.hasPrefix("${") || value.hasPrefix("$") && value.dropFirst().allSatisfy { $0.isLetter || "_/".contains($0) }
            || value.hasPrefix("op://") || value.hasPrefix("rvph_")
    }

    private static let settings: Set<String> = [
        "true", "false", "yes", "no", "on", "off", "none", "null", "nil", "auto", "default", "disabled", "enabled",
    ]

    /// `your-key-here`, `changeme`, `<token>`, `xxxxxxxx`: a template's.
    private static func isPlaceholder(_ value: String) -> Bool {
        let words = value.split { $0.isLetter == false }
        return words.contains { placeholders.contains(String($0)) || ($0.count > 2 && Set($0) == ["x"]) }
            || (value.hasPrefix("<") && value.hasSuffix(">")) || value.allSatisfy { "*.".contains($0) }
    }

    private static let placeholders: Set<String> = [
        "your", "yours", "example", "changeme", "change", "placeholder", "todo", "replace", "insert", "dummy", "here",
        "fixme", "redacted",
    ]

    /// `STRIPE_KEY`, `dbPassword`, `//registry.npmjs.org/:_authToken`. The
    /// last word decides when it says what the value is instead:
    /// `TOKEN_TTL`, `SESSION_DRIVER`.
    private static func namesSecret(_ name: String) -> Bool {
        var words: [String] = []
        var wasLower = false
        for character in name {
            guard character.isLetter else { words.append(""); wasLower = false; continue }
            if words.isEmpty || (wasLower && character.isUppercase) { words.append("") }
            words[words.count - 1] += character.lowercased()
            wasLower = character.isLowercase
        }
        words.removeAll(where: \.isEmpty)
        if let last = words.last, describing.contains(last) { return false }
        return words.contains { word in
            shortSecretWords.contains(word) || secretWords.contains { word.hasPrefix($0) || word.hasSuffix($0) }
        }
    }

    private static let secretWords = [
        "token", "secret", "password", "passwd", "passphrase", "credential", "private", "signing", "signature",
        "webhook", "bearer", "mnemonic", "encrypt", "cookie", "apikey", "accesskey",
    ]
    private static let shortSecretWords: Set<String> = [
        "key", "keys", "pass", "pwd", "pw", "pin", "pat", "auth", "cred", "creds", "cert", "seed", "salt", "dsn", "jwt",
        "hmac", "session", "login", "basic", "passcode", "otp",
    ]
    private static let describing: Set<String> = [
        "ttl", "lifetime", "driver", "method", "type", "provider", "length", "timeout", "expiry", "expires", "enabled",
        "count", "max", "min", "size", "url", "uri", "host", "port", "name", "domain", "region", "algorithm", "prefix",
        "version", "mode", "env", "path", "file", "id", "issuer", "audience", "store", "connection", "scope", "scopes",
        "user", "username", "email",
    ]

    // MARK: Plain text

    /// Words, numbers, paths and addresses a person would write: every
    /// piece is a word or short, and no address carries a sign-in.
    static func isPlain(_ value: String) -> Bool {
        guard value.count <= 300 else { return false }
        if let scheme = value.range(of: "://") {
            let authority = value[scheme.upperBound...].prefix { "/?#".contains($0) == false }
            if authority.contains("@") { return false }
        }
        return value.split { $0.isLetter == false && $0.isNumber == false }.allSatisfy { piece in
            let digits = piece.count(where: \.isNumber)
            if digits == piece.count { return digits <= 12 }
            if digits > 0 { return piece.count <= 8 || piece.drop(while: \.isLetter).allSatisfy(\.isNumber) && piece.count <= 12 }
            return piece.count <= 24 && changesCase(piece) <= 3
        }
    }

    /// How often a small letter is followed by a capital: once for `appName`.
    private static func changesCase(_ word: Substring) -> Int {
        zip(word, word.dropFirst()).count { $0.0.isLowercase && $0.1.isUppercase }
    }
}
