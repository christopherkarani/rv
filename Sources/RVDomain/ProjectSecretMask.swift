import Foundation

/// Secrets sitting in a project's own files become placeholders in the
/// box copy (plan piece 5.3). Pure: the caller reads the file from the
/// copy, passes its text and a function that mints a placeholder for one
/// value (and registers it with the gateway), and writes the result back.
///
/// Read here: `.env` and its variants (`.env.local`, `prod.env`), `.npmrc`
/// and `.yarnrc.yml` auth lines, `.netrc` passwords, `.pypirc` passwords,
/// and credentials inside URLs (`https://user:token@host`,
/// `https://token@host`, `postgres://user:pw@host/db`) in those files and in `.git/config` and
/// `.git-credentials`. A placeholder keeps the value's issuer prefix
/// (`sk-ant-api03-`, `ghp_`, `npm_`) so config checks that look at the
/// shape still pass.
///
/// What this cannot do: a value only sent over something other than HTTPS
/// through rv's gateway (a database password, an ssh key) has no gateway
/// to swap it back, so in the box it is masked and that connection fails.
/// The summary line says so.
public enum ProjectSecretMask {
    public struct Masked: Sendable, Equatable {
        public var text: String
        /// The names masked, in file order (`OPENAI_API_KEY`, `url password`, `url token`).
        public var names: [String]
    }

    /// Mints the placeholder for one value. `prefix` is the issuer prefix
    /// to keep (possibly empty). Return nil to leave the value as it is.
    public typealias Mint = (_ name: String, _ value: String, _ prefix: String) -> String?

    public enum FileKind: Sendable, Equatable {
        case dotenv, npmrc, netrc, pypirc, urlsOnly
    }

    /// The kind of a project-relative `path`, or nil for a file not read.
    public static func kind(ofPath path: String) -> FileKind? {
        let file = path.split(separator: "/").last.map(String.init) ?? path
        let lower = file.lowercased()
        if lower == ".env" || lower.hasPrefix(".env.") || lower.hasSuffix(".env") {
            // A template carries examples, not keys.
            if lower.hasSuffix(".example") || lower.hasSuffix(".sample") || lower.hasSuffix(".template")
                || lower == ".env.schema"
            {
                return nil
            }
            return .dotenv
        }
        switch lower {
        case ".npmrc", ".yarnrc", ".yarnrc.yml": return .npmrc
        case ".netrc", "_netrc": return .netrc
        case ".pypirc": return .pypirc
        case ".git-credentials": return .urlsOnly
        default: break
        }
        if path.hasSuffix(".git/config") || path == ".git/config" { return .urlsOnly }
        return nil
    }

    public static func mask(_ text: String, kind: FileKind, mint: Mint) -> Masked {
        var names: [String] = []
        var lines = lines(of: kind == .netrc ? netrcPasswords(text, mint: mint, names: &names) : text)
        var index = 0
        while index < lines.count {
            let line = lines[index].text
            switch kind {
            case .dotenv:
                let (replaced, consumed) = dotenvLine(lines, at: index, mint: mint, names: &names)
                let end = lines[index + consumed - 1].end
                lines.replaceSubrange(index..<(index + consumed), with: [Line(text: replaced, end: end)])
            case .npmrc:
                lines[index].text = afterKey(line, keys: ["_authToken", "_auth", "_password", "npmAuthToken", "npmAuthIdent"],
                    separators: ["=", ":"], mint: mint, names: &names)
            case .pypirc:
                lines[index].text = afterKey(line, keys: ["password"], separators: ["=", ":"], mint: mint, names: &names)
            case .netrc, .urlsOnly:
                break
            }
            lines[index].text = urlCredentials(lines[index].text, mint: mint, names: &names)
            index += 1
        }
        return Masked(text: lines.map { $0.text + $0.end }.joined(), names: names)
    }

    /// One line and what ended it (`\n`, `\r\n`, `\r`; empty at the end of the file).
    struct Line {
        var text: String
        var end: String
    }

    /// `text` cut at every line ending. Swift reads `\r\n` as one character,
    /// so a split on `\n` alone finds no lines in a file saved on Windows.
    static func lines(of text: String) -> [Line] {
        var lines: [Line] = []
        var rest = Substring(text)
        while let end = rest.firstIndex(where: { $0 == "\n" || $0 == "\r\n" || $0 == "\r" }) {
            lines.append(Line(text: String(rest[..<end]), end: String(rest[end])))
            rest = rest[rest.index(after: end)...]
        }
        lines.append(Line(text: String(rest), end: ""))
        return lines
    }

    /// `rv masked 3 keys in the box copy (.env, .npmrc).` plus the note on
    /// non-HTTPS secrets when any was a URL password.
    public static func summary(count: Int, files: [String], urlPasswords: Bool) -> String? {
        guard count > 0 else { return nil }
        let noun = count == 1 ? "key" : "keys"
        var line = "rv masked \(count) \(noun) in the box copy (\(files.joined(separator: ", ")))."
        if urlPasswords {
            line += " Passwords in database or other non-HTTPS URLs stay masked in the box, so those connections fail there."
        }
        return line
    }

    // MARK: dotenv

    /// Name words that mark a value as a secret.
    static let secretWords = ["KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "PASS", "PWD", "CREDENTIAL", "AUTH",
        "PRIVATE", "DSN", "COOKIE", "SESSION", "SALT", "SIGNING", "WEBHOOK", "APIKEY", "PRIVATEKEY", "SECRETKEY",
        "KEYPAIR", "MNEMONIC"]

    static func isSecretName(_ name: String) -> Bool {
        let words = name.uppercased().split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == "." }).map(String.init)
        // `PUBLIC_KEY`, `KEY_ID` alone are identifiers, not secrets.
        if words.contains("PUBLIC") || words.last == "ID" || words.last == "PATH" || words.last == "FILE" { return false }
        return words.contains(where: secretWords.contains)
    }

    /// Prefixes of known key formats, longest first.
    static let issuerPrefixes = [
        "sk-ant-api03-", "sk-ant-admin01-", "sk-proj-", "sk-svcacct-", "sk-admin-", "github_pat_", "sk_live_",
        "sk_test_", "rk_live_", "rk_test_", "glpat-", "xoxb-", "xoxp-", "xoxa-", "ghp_", "gho_", "ghu_", "ghs_",
        "ghr_", "npm_", "pypi-", "hf_", "sk-",
    ]

    public static func issuerPrefix(of value: String) -> String {
        issuerPrefixes.first(where: value.hasPrefix) ?? ""
    }

    static func looksLikeKey(_ value: String) -> Bool {
        issuerPrefix(of: value).isEmpty == false && value.count >= 20
    }

    /// Whether the entry is a secret, by its name or its value. A value that
    /// is already a placeholder counts, whatever its name, so homecoming
    /// finds a value that was masked for a shape the placeholder lacks.
    static func isSecret(name: String, value: String) -> Bool {
        isSecretName(name) || looksLikeKey(value) || isSeedPhrase(value) || isStellarSecret(value)
            || isWalletName(name) && isRawPrivateKey(value) || value.contains("rvph_")
    }

    /// Name words of a wallet's key. They also name addresses, numbers and
    /// flags (`WALLET_ADDRESS`, `DB_SEED=true`), so the value must be key-shaped too.
    static let walletWords = ["PK", "SK", "SEED", "WALLET", "DEPLOYER", "SIGNER", "OWNER", "MINTER", "RELAYER", "ACCOUNT"]

    /// Name words of public 32-byte values (`DEPLOYER_TX_HASH`).
    static let publicHexWords = ["TX", "TXN", "HASH", "TXHASH", "DIGEST", "ROOT", "PUBLIC", "ID"]

    static func isWalletName(_ name: String) -> Bool {
        let words = name.uppercased().split(whereSeparator: { $0 == "_" || $0 == "-" || $0 == "." }).map(String.init)
        return words.contains(where: walletWords.contains) && words.contains(where: publicHexWords.contains) == false
    }

    /// 32 bytes in hex, with or without `0x`: an EVM or ed25519 private key,
    /// or any hash, which is why the name has to agree.
    static func isRawPrivateKey(_ value: String) -> Bool {
        let digits = value.hasPrefix("0x") ? value.dropFirst(2) : Substring(value)
        return digits.utf8.count == 64 && digits.allSatisfy { $0.isASCII && $0.isHexDigit }
    }

    /// A Stellar secret key: `S` and 55 base32 characters. Public keys start with `G`.
    static func isStellarSecret(_ value: String) -> Bool {
        value.utf8.count == 56 && value.hasPrefix("S")
            && value.utf8.allSatisfy { (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) || (UInt8(ascii: "2")...UInt8(ascii: "7")).contains($0) }
    }

    /// The shape of a BIP-39 seed phrase: 12, 15, 18, 21 or 24 lowercase
    /// words of 3 to 8 letters, as in every English word list.
    static func isSeedPhrase(_ value: String) -> Bool {
        let words = value.split(whereSeparator: \.isWhitespace)
        return [12, 15, 18, 21, 24].contains(words.count) && words.allSatisfy { word in
            (3...8).contains(word.utf8.count) && word.utf8.allSatisfy { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) }
        }
    }

    /// One `.env` entry starting at `lines[index]`: the replacement line and
    /// how many input lines it consumed (a quoted value may span lines).
    static func dotenvLine(_ lines: [Line], at index: Int, mint: Mint, names: inout [String]) -> (String, Int) {
        let line = lines[index].text
        // A file saved on Windows may start with a byte-order mark.
        let trimmed = line.drop(while: { $0 == " " || $0 == "\t" || $0 == "\u{FEFF}" })
        guard trimmed.isEmpty == false, trimmed.first != "#", let equals = trimmed.firstIndex(of: "=") else {
            return (line, 1)
        }
        let lead = String(line[..<trimmed.startIndex])
        var key = trimmed[..<equals]
        var export = ""
        if key.hasPrefix("export ") || key.hasPrefix("export\t") {
            export = String(key.prefix(7))
            key = key.dropFirst(7)
        }
        let name = key.trimmingCharacters(in: [" ", "\t"])
        guard name.isEmpty == false, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." || $0 == "-" })
        else { return (line, 1) }
        let afterEquals = trimmed[trimmed.index(after: equals)...]
        let spacing = String(afterEquals.prefix(while: { $0 == " " || $0 == "\t" }))
        var rest = afterEquals.dropFirst(spacing.count)
        let head = lead + export + String(key) + "=" + spacing
        if let quote = rest.first, quote == "\"" || quote == "'" || quote == "`" {
            rest = rest.dropFirst()
            // Find the closing quote, across lines if need be.
            var value = ""
            var consumed = 1
            var current = rest
            while true {
                if let close = closingQuote(current, quote: quote) {
                    value += current[..<close]
                    let tail = String(current[current.index(after: close)...])
                    let after = tail.first(where: { $0 != " " && $0 != "\t" })
                    guard after == nil || after == "#" else { break }
                    guard isSecret(name: name, value: value), value.isEmpty == false,
                        let placeholder = mint(name, value, issuerPrefix(of: value))
                    else { return (line, 1) }
                    names.append(name)
                    return (head + String(quote) + placeholder + String(quote) + tail, consumed)
                }
                guard index + consumed < lines.count, consumed < 200 else { break }
                value += current + lines[index + consumed - 1].end
                current = Substring(lines[index + consumed].text)
                consumed += 1
            }
            // The quote never closes, or closes in the middle of something
            // (`"C:\dir\"`, `"a"b"`): the rest of this line is the value.
            let open = String(rest.reversed().drop(while: { $0 == " " || $0 == "\t" }).reversed())
            guard open.isEmpty == false, isSecret(name: name, value: open),
                let placeholder = mint(name, open, issuerPrefix(of: open))
            else { return (line, 1) }
            names.append(name)
            return (head + String(quote) + placeholder + String(rest.dropFirst(open.count)), 1)
        }
        // Unquoted: the value ends at ` #` (an inline comment) or the line end.
        var value = rest
        var tail = ""
        if let comment = rest.range(of: " #") ?? rest.range(of: "\t#") {
            value = rest[..<comment.lowerBound]
            tail = String(rest[comment.lowerBound...])
        }
        let core = value.trimmingCharacters(in: [" ", "\t"])
        let trailing = String(value.dropFirst(core.count))
        guard core.isEmpty == false, isSecret(name: name, value: core),
            // A URL whose only secret is its password is left to `urlCredentials`.
            core.contains("://") == false || isSecretName(name) && userInfoPassword(core) == nil,
            let placeholder = mint(name, core, issuerPrefix(of: core))
        else { return (line, 1) }
        names.append(name)
        return (head + placeholder + trailing + tail, 1)
    }

    static func closingQuote(_ text: Substring, quote: Character) -> Substring.Index? {
        var index = text.startIndex
        while index < text.endIndex {
            let character = text[index]
            if character == "\\", quote == "\"" {
                index = text.index(after: index)
                if index < text.endIndex { index = text.index(after: index) }
                continue
            }
            if character == quote { return index }
            index = text.index(after: index)
        }
        return nil
    }

    // MARK: other formats

    /// `key<sep>value`: the value after the first listed key on the line.
    static func afterKey(_ line: String, keys: [String], separators: [Character], mint: Mint, names: inout [String])
        -> String
    {
        for key in keys {
            guard let range = line.range(of: key) else { continue }
            var rest = line[range.upperBound...]
            let gap = rest.prefix(while: { $0 == " " || $0 == "\t" })
            rest = rest.dropFirst(gap.count)
            guard let separator = rest.first, separators.contains(separator) else { continue }
            rest = rest.dropFirst()
            let space = rest.prefix(while: { $0 == " " || $0 == "\t" })
            rest = rest.dropFirst(space.count)
            var quote = ""
            if let first = rest.first, first == "\"" || first == "'" {
                quote = String(first)
                rest = rest.dropFirst()
            }
            let value = rest.prefix(while: { quote.isEmpty ? ($0 != " " && $0 != "\t") : String($0) != quote })
            guard value.isEmpty == false, value.hasPrefix("${") == false,
                let placeholder = mint(key, String(value), issuerPrefix(of: String(value)))
            else { return line }
            names.append(key)
            return String(line[..<value.startIndex]) + placeholder + String(line[value.endIndex...])
        }
        return line
    }

    /// `machine host login me password secret`, the words apart by any
    /// whitespace: one line, tabs, or a line each. The word after `password`
    /// is masked (a `"quoted one"` whole), whatever it is, and so is a login
    /// name that is itself a key (`login ghp_… password x-oauth-basic`).
    static func netrcPasswords(_ text: String, mint: Mint, names: inout [String]) -> String {
        var out = ""
        var rest = Substring(text)
        // The last two words, lowercased: `login password password x` is a
        // user called password.
        var previous = "", beforePrevious = ""
        while rest.isEmpty == false {
            let gap = rest.prefix(while: isNetrcSpace)
            out += gap
            rest = rest.dropFirst(gap.count)
            var word = rest.prefix(while: { isNetrcSpace($0) == false })
            guard word.isEmpty == false else { break }
            let isUserName = ["machine", "login", "account"].contains(beforePrevious) && word.lowercased() == "password"
            guard previous == "password", isUserName == false else {
                if previous == "login", looksLikeKey(String(word)),
                    let placeholder = mint("login", String(word), issuerPrefix(of: String(word)))
                {
                    names.append("netrc login")
                    out += placeholder
                } else {
                    out += word
                }
                rest = rest[word.endIndex...]
                (beforePrevious, previous) = (previous, word.lowercased())
                continue
            }
            var quote = ""
            if word.first == "\"" {
                quote = "\""
                let body = rest.dropFirst()
                let line = body.prefix(while: { $0.isNewline == false })
                word = closingQuote(line, quote: "\"").map { line[..<$0] } ?? line
            }
            out += quote
            if word.isEmpty == false, let placeholder = mint("password", String(word), "") {
                names.append("netrc password")
                out += placeholder
            } else {
                out += word
            }
            rest = rest[word.endIndex...]
            if quote.isEmpty == false, rest.first == "\"" {
                out += quote
                rest = rest.dropFirst()
            }
            (beforePrevious, previous) = ("password", "")
        }
        return out
    }

    private static func isNetrcSpace(_ character: Character) -> Bool {
        character.isASCII && character.isWhitespace
    }

    /// Every `scheme://user:password@` on the line, password masked, and
    /// the user part too when it is itself a token.
    static func urlCredentials(_ line: String, mint: Mint, names: inout [String]) -> String {
        var out = ""
        var rest = Substring(line)
        while let scheme = rest.range(of: "://") {
            let isHTTP = ["http", "https"].contains(where: rest[..<scheme.lowerBound].suffix(5).lowercased().hasSuffix)
            out += rest[..<scheme.upperBound]
            rest = rest[scheme.upperBound...]
            let authorityEnd = rest.firstIndex(where: { "/?# \t\"'".contains($0) }) ?? rest.endIndex
            let authority = rest[..<authorityEnd]
            guard let at = authority.lastIndex(of: "@") else { continue }
            let colon = authority[..<at].firstIndex(of: ":")
            let user = authority[..<(colon ?? at)]
            let secret = colon.map { authority[authority.index(after: $0)..<at] }
            if isToken(user, password: secret, isHTTP: isHTTP),
                let placeholder = mint("url token", String(user), issuerPrefix(of: String(user)))
            {
                names.append("url token")
                out += placeholder
                rest = rest[user.endIndex...]
            }
            guard let colon, let password = secret else { continue }
            guard password.isEmpty == false, password.contains("rvph_") == false,
                let placeholder = mint("url password", String(password), issuerPrefix(of: String(password)))
            else { continue }
            names.append("url password")
            out += rest[...colon]
            out += placeholder
            rest = rest[at...]
        }
        return out + rest
    }

    /// Whether a URL's user part is a token rather than a login name: a
    /// known key format anywhere, and in a web URL with no real password
    /// (`https://token@`, `token:@`, `token:x-oauth-basic@`) also any long
    /// name with a digit in it. `git`, `chris` and `chris%40example.com` stay.
    static func isToken(_ user: Substring, password: Substring?, isHTTP: Bool) -> Bool {
        if looksLikeKey(String(user)) || user.contains("rvph_") { return true }
        guard isHTTP, user.isEmpty == false else { return false }
        if password == "x-oauth-basic" { return true }
        guard password?.isEmpty != false else { return false }
        return user.count >= 20 && user.contains(where: \.isNumber) && user.contains("%40") == false
    }

    static func userInfoPassword(_ url: String) -> String? {
        guard let scheme = url.range(of: "://") else { return nil }
        let rest = url[scheme.upperBound...]
        let authority = rest.prefix(while: { "/?#".contains($0) == false })
        guard let at = authority.lastIndex(of: "@"), let colon = authority[..<at].firstIndex(of: ":") else { return nil }
        let password = authority[authority.index(after: colon)..<at]
        return password.isEmpty ? nil : String(password)
    }
}
