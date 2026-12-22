import Foundation

/// What `rv mcp list` may show about a host's server entry. Env and header
/// values never leave this type; args and URLs are shown with anything
/// credential-like replaced.
public enum MCPRedaction {
    public static let mask = "<redacted>"

    static let secretWords: Set<String> = [
        "TOKEN", "KEY", "APIKEY", "SECRET", "PASSWORD", "PASSWD", "PASS", "PWD", "PASSPHRASE",
        "CREDENTIAL", "CREDENTIALS", "AUTH", "AUTHORIZATION", "BEARER", "PAT", "COOKIE", "DSN", "WEBHOOK",
    ]

    static let tokenPrefixes = [
        "sk-", "sk_", "pk_live_", "rk_live_", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "glpat-",
        "xoxb-", "xoxp-", "xapp-", "AKIA", "ASIA", "AIza", "hf_", "ctx7sk", "npm_", "pplx-", "shpat_",
        "dop_v1_", "lin_api_", "phc_", "phx_", "ntn_", "secret_", "figd_", "sbp_", "eyJ",
    ]

    /// Env var, header or flag names that usually carry a credential.
    /// Words split on non-alphanumerics and camelCase humps, so
    /// `clientSecret`, `accessToken`, and `oauth2Token` read as their parts.
    public static func isSecretName(_ name: String) -> Bool {
        // Trailing digits do not rename a credential: TOKEN2, apiKey2.
        nameWords(name).contains { word in
            secretWords.contains(word) || secretWords.contains(trimmed(ofTrailingDigits: word))
        }
    }

    private static func trimmed(ofTrailingDigits word: String) -> String {
        var word = word
        while word.last?.isNumber == true { word.removeLast() }
        return word
    }

    private static func nameWords(_ name: String) -> [String] {
        let characters = Array(name)
        var words: [String] = []
        var current = ""
        func flush() {
            if current.isEmpty == false { words.append(current.uppercased()) }
            current = ""
        }
        for index in characters.indices {
            let character = characters[index]
            guard character.isLetter || character.isNumber else {
                flush()
                continue
            }
            if character.isUppercase, let previous = current.last {
                let nextIsLower = index + 1 < characters.count && characters[index + 1].isLowercase
                if previous.isLowercase || previous.isNumber || (previous.isUppercase && nextIsLower) { flush() }
            }
            current.append(character)
        }
        flush()
        return words
    }

    /// `${VAR}`, `$VAR`, `${env:VAR}`, `{env:VAR}`, `${input:id}`: a pointer, not a value.
    public static func isReference(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("${"), trimmed.hasSuffix("}") { return true }
        if trimmed.hasPrefix("{env:"), trimmed.hasSuffix("}") { return true }
        if trimmed.hasPrefix("$"), trimmed.dropFirst().allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }),
            trimmed.count > 1
        {
            return true
        }
        return false
    }

    public static func looksLikeToken(_ value: String) -> Bool {
        if tokenShape(value) { return true }
        // A token spelled in compatibility lookalikes (fullwidth, circled)
        // reads as itself once folded.
        let folded = value.precomposedStringWithCompatibilityMapping
        return folded != value && tokenShape(folded)
    }

    private static func tokenShape(_ value: String) -> Bool {
        if value.contains("://") || value.hasPrefix("/") || value.hasPrefix("~") || value.hasPrefix(".") { return false }
        if value.contains(" ") { return false }
        if tokenPrefixes.contains(where: { value.hasPrefix($0) && value.count >= $0.count + 8 }) { return true }
        guard value.count >= 24, value.contains("/") == false, value.contains("@") == false else { return false }
        let allowed = value.unicodeScalars.allSatisfy {
            ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || "-_.=+:".unicodeScalars.contains($0)
        }
        let digits = value.filter(\.isNumber).count
        let letters = value.filter(\.isLetter).count
        return allowed && digits >= 4 && letters >= 4
    }

    /// A path segment that is a token, including `.ghp_…`, `~ghp_…`, `/opt/ghp_…`,
    /// `ghp_… x`, `ingest\ghp_…`, `ingest#ghp_…`, and a token after `;`, `?`,
    /// `&`, `:`, `,`, `|`, `@`, or a decoded NUL.
    public static func pathSegmentCarriesToken(_ segment: String) -> Bool {
        let decoded = revealedDecode(segment)
        if decoded.stoppedEarly { return true }
        // Drop format characters and U+00A0 before the prefix and length checks.
        // A no-break space inside `ghp_` would otherwise leave a 23-character piece.
        let text = withoutInvisibleBreaks(decoded.text)
        if looksLikeToken(text) { return true }
        if text.split(whereSeparator: isTokenSeparator).contains(where: { looksLikeToken(String($0)) }) {
            return true
        }
        return containsEmbeddedPrefix(text)
    }

    /// A known prefix such as `ghp_` or `sk-` counts even when `_`, `+`, or `-` hides it.
    /// Zero-width characters are removed first so they cannot split `ghp_`.
    /// The compatibility-folded spelling is searched too, so a prefix written
    /// in fullwidth or circled letters (`ｇｈｐ＿…`) still reads as itself.
    static func containsEmbeddedPrefix(_ text: String) -> Bool {
        let stripped = withoutInvisibleBreaks(text)
        if containsPrefixSpelling(stripped) { return true }
        let folded = stripped.precomposedStringWithCompatibilityMapping
        return folded != stripped && containsPrefixSpelling(folded)
    }

    private static func containsPrefixSpelling(_ text: String) -> Bool {
        for prefix in tokenPrefixes {
            var search = text.startIndex
            while let range = text.range(of: prefix, range: search..<text.endIndex) {
                if text[range.lowerBound...].count >= prefix.count + 8 { return true }
                search = range.upperBound
            }
        }
        return false
    }

    /// Strip by scalar, classified by Unicode property rather than by listed
    /// codepoint: grapheme extenders, default-ignorable scalars, format
    /// characters (Cf, including bidi controls and tag characters), controls
    /// other than LF and CR, and whitespace other than U+0020 and U+0085 are
    /// removed before a prefix or length check. U+0020 stays, so a space
    /// still separates two intact prefixes.
    ///
    /// A scalar whose compatibility fold is whitespace and marks only (a
    /// spacing mark that folds to space plus a combining mark) is dropped;
    /// every other scalar keeps its own spelling. Compatibility-lookalike
    /// prefixes (`ｇｈｐ＿…`) are caught by the folded second pass in the
    /// prefix searches, not by rewriting text here — rewriting would turn
    /// an inserted ① into a material digit and split the prefix it hides.
    static func withoutInvisibleBreaks(_ text: String) -> String {
        var output = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if invisibleBreak(scalar) { continue }
            let folded = String(scalar).decomposedStringWithCompatibilityMapping.unicodeScalars
            if folded.count == 1, folded.first == scalar {
                output.append(scalar)
            } else if folded.contains(where: isLetterOrNumber)
                || folded.allSatisfy({ $0.properties.isWhitespace == false })
            {
                output.append(scalar)
            }
        }
        return String(output)
    }

    private static func invisibleBreak(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isGraphemeExtend { return true }
        if scalar.properties.isDefaultIgnorableCodePoint { return true }
        switch scalar.properties.generalCategory {
        case .format, .unassigned, .privateUse:
            return true
        case .control:
            return scalar.value != 0x0A && scalar.value != 0x0D
        default:
            break
        }
        return scalar.properties.isWhitespace && scalar.value != 0x20 && scalar.value != 0x85
    }

    private static func isLetterOrNumber(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
            .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }

    /// Percent-decode to a fixed point. A dangling `%` does not stop the other
    /// escapes. If the bound is hit while an encoded separator remains, callers
    /// treat the value as a secret.
    public static func repeatedDecode(_ value: String) -> String {
        percentDecode(value).text
    }

    private static let decodeBound = 32

    struct PercentPass {
        var text: String
        var stoppedEarly: Bool
    }

    private static func percentDecode(_ value: String) -> PercentPass {
        var current = value
        for _ in 0..<decodeBound {
            guard current.contains("%") else { return PercentPass(text: current, stoppedEarly: false) }
            let next = current.removingPercentEncoding ?? lenientPercentDecode(current)
            if next == current { return PercentPass(text: current, stoppedEarly: false) }
            current = next
        }
        // The bound was hit before a fixed point. A leftover `%09`, `%0A`, `%0D`,
        // or an encoded token is still a secret. Do not peek for a mark set.
        guard current.contains("%") else { return PercentPass(text: current, stoppedEarly: false) }
        let next = current.removingPercentEncoding ?? lenientPercentDecode(current)
        return PercentPass(text: current, stoppedEarly: next != current)
    }

    /// Decode, then while stripping a byte joins `%` to the following hex, decode that
    /// spelling again. Each pass uses the same cap. `%%0067hp_` is `%` + NUL + `67hp_`
    /// until the NUL is gone, and a second NUL inside the next escape is the same step.
    /// A strip that does not unlock another escape keeps the spelling already in hand, so a
    /// variation selector after `://` is still visible to the userinfo check.
    static func revealedDecode(_ value: String) -> PercentPass {
        var pass = percentDecode(value)
        if pass.stoppedEarly { return pass }
        for _ in 0..<decodeBound {
            let stripped = withoutInvisibleBreaks(pass.text)
            if stripped == pass.text { return pass }
            let again = percentDecode(stripped)
            if again.stoppedEarly { return again }
            if again.text == stripped { return pass }
            pass = again
        }
        let stripped = withoutInvisibleBreaks(pass.text)
        guard stripped != pass.text else { return pass }
        let again = percentDecode(stripped)
        if again.stoppedEarly || again.text != stripped {
            return PercentPass(text: pass.text, stoppedEarly: true)
        }
        return pass
    }

    private static func isTokenSeparator(_ character: Character) -> Bool {
        character == "." || character == "~" || character == "#" || character == "\\" || character == "/"
            || character == ";" || character == "?" || character == "&" || character == ":" || character == ","
            || character == "|" || character == "@" || character == "=" || character == "+"
            || character == "\"" || character == "'" || character == "\u{200B}"
            || character == "\0" || character.isWhitespace
    }

    /// Decode every valid `%HH` and leave a `%` that is not an escape in place.
    private static func lenientPercentDecode(_ value: String) -> String {
        var output = ""
        var bytes: [UInt8] = []
        func flush() {
            guard bytes.isEmpty == false else { return }
            if let text = String(bytes: bytes, encoding: .utf8) {
                output += text
            } else {
                output += String(String.UnicodeScalarView(bytes.compactMap(Unicode.Scalar.init)))
            }
            bytes.removeAll(keepingCapacity: true)
        }
        var index = value.startIndex
        while index < value.endIndex {
            if value[index] == "%",
                let first = value.index(index, offsetBy: 1, limitedBy: value.endIndex), first < value.endIndex,
                let second = value.index(first, offsetBy: 1, limitedBy: value.endIndex), second < value.endIndex,
                let high = hexNibble(value[first]), let low = hexNibble(value[second])
            {
                bytes.append((high << 4) | low)
                index = value.index(after: second)
                continue
            }
            flush()
            output.append(value[index])
            index = value.index(after: index)
        }
        flush()
        return output
    }

    static func hexNibble(_ character: Character) -> UInt8? {
        guard let ascii = character.asciiValue else { return nil }
        switch ascii {
        case 48...57: return ascii - 48
        case 65...70: return ascii - 55
        case 97...102: return ascii - 87
        default: return nil
        }
    }

    /// An env or header value that hides a second token prefix, or a token that
    /// appears only after percent-decode. A bare `ctx7sk-` or `sk-` still looks like
    /// a token and stays `${secret:NAME}`. An unfinished percent-decode is a secret
    /// even when the partial text is not a token.
    static func credentialHidesAnotherSecret(_ value: String) -> Bool {
        let pass = revealedDecode(value)
        if pass.stoppedEarly { return true }
        let decoded = withoutInvisibleBreaks(pass.text)
        if secretPrefixCount(decoded) >= 2 { return true }
        // `%67hp_` still contains `hp_`, so a raw prefix search is not enough.
        // A strip that does not form `%HH` leaves `pass.text` unchanged; the token is in `decoded`.
        // A bare `ctx7sk-` or `sk-` is unchanged on both, so it stays `${secret:NAME}`.
        if pass.text != value || decoded != pass.text {
            if looksLikeToken(decoded) || containsEmbeddedPrefix(decoded) { return true }
        }
        // Whitespace other than U+0020, a format scalar, a spacing mark whose NFKD contains U+0020,
        // and a combining mark, including an alphabetic one, join one `ghp_`. The prefix count stays 1.
        // U+0020 stays, so `Bearer ` plus a token is still one secret reference.
        // U+0903, U+0E33, U+0EB3, and U+1F3FB leave this join. U+FF9E was already removed by the strip above.
        let joined = textJoiningHiddenBreaks(decoded)
        if joined != decoded, looksLikeToken(joined) || containsEmbeddedPrefix(joined) { return true }
        // The raw spelling keeps `%2F` inside the user. The revealed spelling is what `%%0040` becomes,
        // including a nested scheme and the same URL in a query.
        if passwordSitsInAuthority(value) || passwordSitsInAuthority(pass.text) { return true }
        if argumentUserinfoIsRefused(pass.text) { return true }
        guard looksLikeToken(decoded) else { return false }
        return hidesAnotherSecret(decoded)
    }

    /// Drop whitespace other than U+0020, a default-ignorable or format scalar, a spacing mark
    /// whose NFKD contains U+0020 (U+00A8 and the other marks the prefix count already drops),
    /// and a combining mark, including an alphabetic one. `Bearer ` (U+0020) plus one token stays intact.
    /// U+0301, U+0308, and U+0345 leave, so a digit or a hyphen under one of them still joins as that scalar.
    /// U+FF9E stays, so `g` plus that mark does not become `ghp_` in this join.
    static func textJoiningHiddenBreaks(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { joinDrops($0) == false }))
    }

    /// The scheme token. Same drops as the prefix join, plus a grapheme extender.
    /// U+FF9E leaves here and stays in `textJoiningHiddenBreaks`.
    static func textJoiningSchemeMarks(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { scalar in
            joinDrops(scalar) == false && scalar.properties.isGraphemeExtend == false
        }))
    }

    /// True when `textJoiningHiddenBreaks` removes this scalar. U+0020 stays.
    /// A combining mark is removed here and is not a prefix separator, so `-` and `_` stay attached.
    /// U+0E33, U+0EB3, U+1F3FB–U+1F3FF, and the C1 controls other than U+0085 leave too.
    /// U+FF9E does not. The letters of `ghp_`, `sk-`, `ctx7`, and `AKIA` do not.
    static func joinDrops(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value == 0x20 { return false }
        if scalar.properties.isWhitespace { return true }
        if scalar.properties.isDefaultIgnorableCodePoint { return true }
        if scalar.properties.generalCategory == .format { return true }
        if nonLetterMark(scalar) { return true }
        if scalar.value == 0x0E33 || scalar.value == 0x0EB3 { return true }
        if scalar.value >= 0x1F3FB && scalar.value <= 0x1F3FF { return true }
        switch scalar.value {
        case 0x80...0x84, 0x86...0x9F:
            return true
        default:
            break
        }
        return dropsForPrefixCount(scalar)
    }

    /// Separators dropped only for the prefix count. `-` and `_` stay, so `sk-` and `ctx7sk` still match.
    /// U+0020 is whitespace here and is not removed from the stored value.
    /// A compatibility twin (NFKD) of one of these separators is the same separator. U+037E is `;`.
    private static func textForPrefixCount(_ text: String) -> String {
        let scalars = withoutInvisibleBreaks(text).unicodeScalars.filter { scalar in
            if scalar.properties.isWhitespace { return false }
            return dropsForPrefixCount(scalar) == false
        }
        return String(String.UnicodeScalarView(scalars))
    }

    /// A scalar splits a token prefix unless it can be part of one. Only
    /// letters and numbers stay (ASCII letters, digits, `-`, and `_` are the
    /// prefix alphabet itself); every other scalar — any symbol, mark,
    /// punctuation, separator, format, control, or unassigned codepoint —
    /// separates, classified by Unicode general category rather than by
    /// listed range, so the next dingbat (U+2619 and beyond) separates too.
    /// The Unicode 15/16 Prepend letters (category Lo) are listed explicitly:
    /// they glue to the following character, so a port or `@` behind one must
    /// still join. A compatibility twin (NFKD) of a separator separates too
    /// (handled in `dropsForPrefixCount`).
    private static func dropsForPrefixCount(_ scalar: Unicode.Scalar) -> Bool {
        if isPrefixSeparator(scalar) { return true }
        let folded = String(scalar).decomposedStringWithCompatibilityMapping
        return folded.unicodeScalars.contains { isPrefixSeparator($0) }
    }

    private static func isPrefixSeparator(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0D4E, 0x111C2, 0x111C3, 0x1193F, 0x11941, 0x11A3A, 0x11A84...0x11A89, 0x11D46, 0x11F02, 0x113D1:
            return true
        default:
            break
        }
        if scalar.properties.isDefaultIgnorableCodePoint { return true }
        if scalar.isASCII {
            switch scalar.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x5F:
                return false
            default:
                return true
            }
        }
        switch scalar.properties.generalCategory {
        case .letterNumber, .otherNumber:
            // Enclosed and styled numbers (circled, negative-circled, roman,
            // fractions) are never the material digits of a prefix. Foundation
            // does not fold every one of them — ⓫ stays ⓫ — so they separate
            // by category instead of by fold.
            return true
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
            .decimalNumber:
            // Genuine letters and decimal digits stay. Compatibility
            // lookalikes whose fold is plain ASCII — fullwidth forms,
            // superscripts — separate, so inserting one inside `ghp_` joins
            // the prefix instead of splitting it.
            let folded = String(scalar).decomposedStringWithCompatibilityMapping
            return folded.unicodeScalars.allSatisfy(\.isASCII)
        default:
            return true
        }
    }

    /// Known prefixes. A match leaves its last character in place, so `AKIA`/`AIza` share that
    /// character and both count. `sk-` inside `ctx7sk` does not start on the last character, so
    /// `ctx7sk-…` stays one prefix.
    /// Separators and whitespace are not part of a prefix. Dropping them for the count rejoins
    /// `g.hp_`, `g/hp_`, and `g hp_` without removing U+0020 from the value itself. A space
    /// between two intact prefixes still counts as two.
    static func secretPrefixCount(_ text: String) -> Int {
        // The folded spelling counts too: a prefix in fullwidth or circled
        // letters is still a prefix for the second-secret check.
        let folded = text.precomposedStringWithCompatibilityMapping
        return max(prefixCount(text), folded == text ? 0 : prefixCount(folded))
    }

    private static func prefixCount(_ text: String) -> Int {
        let text = textForPrefixCount(text)
        var count = 0
        var index = text.startIndex
        while index < text.endIndex {
            let rest = text[index...]
            if let match = tokenPrefixes.filter({ rest.hasPrefix($0) && rest.count >= $0.count + 8 })
                .max(by: { $0.count < $1.count })
            {
                count += 1
                let step = max(match.count - 1, 1)
                index = text.index(index, offsetBy: step)
            } else {
                index = text.index(after: index)
            }
        }
        return count
    }

    /// True when a token-shaped value also carries a path, fragment, userinfo, or a second token.
    static func hidesAnotherSecret(_ decoded: String) -> Bool {
        let decoded = withoutInvisibleBreaks(decoded)
        if decoded.contains("/") || decoded.contains("#") || decoded.contains("|") || decoded.contains("@") { return true }
        if containsUserinfoSpelling(decoded) { return true }
        let pieces = decoded.split(whereSeparator: isTokenSeparator)
        if pieces.dropFirst().contains(where: { pathSegmentCarriesToken(String($0)) }) { return true }
        guard let prefix = leadingTokenPrefix(decoded) else { return containsEmbeddedPrefix(decoded) }
        let drop = prefix.count > 1 ? prefix.count - 1 : prefix.count
        return containsEmbeddedPrefix(String(decoded.dropFirst(drop)))
    }

    /// The longest known prefix at the start, so `ctx7sk-…` is not read as a shorter prefix.
    private static func leadingTokenPrefix(_ text: String) -> String? {
        tokenPrefixes.filter { text.hasPrefix($0) && text.count >= $0.count + 8 }
            .max(by: { $0.count < $1.count })
    }

    /// A query value that is itself a URL with userinfo, a fragment, a token
    /// path, or another nested secret. `//user:pass@host` counts. Backslashes
    /// and repeated percent-encoding are decoded first.
    public static func urlCarriesSecret(_ value: String, depth: Int = 0) -> Bool {
        if depth > 4 { return true }
        let trimmed = slashNormalized(value).trimmingCharacters(in: .whitespacesAndNewlines)
        // Userinfo is read from the text itself. A space or a second encoding layer
        // can make URLComponents fail before it would have set user and password.
        if containsUserinfoSpelling(trimmed) { return true }
        guard trimmed.contains("://") || trimmed.hasPrefix("//") else { return false }
        guard let components = URLComponents(string: trimmed), let host = components.host, host.isEmpty == false else {
            return pathCarriesSecret(trimmed)
        }
        if components.user != nil || components.password != nil || components.fragment != nil { return true }
        if hostCarriesSecret(host) { return true }
        if pathCarriesSecret(components.percentEncodedPath) { return true }
        if queryCarriesSecret(encoded: components.percentEncodedQuery ?? rawQuery(trimmed), items: components.queryItems, depth: depth) {
            return true
        }
        return false
    }

    /// The query string from `text`, including a dangling `%` that makes `queryItems` nil.
    public static func rawQuery(_ text: String) -> String? {
        guard let question = text.firstIndex(of: "?") else { return nil }
        let rest = text[text.index(after: question)...]
        if let hash = rest.firstIndex(of: "#") { return String(rest[..<hash]) }
        return String(rest)
    }

    /// Parsed items and the raw query. An invalid percent escape must not skip the query.
    public static func queryCarriesSecret(encoded: String?, items: [URLQueryItem]?, depth: Int = 0) -> Bool {
        if let encoded, encoded.isEmpty == false, queryTextCarriesSecret(encoded, depth: depth) { return true }
        for item in items ?? [] {
            if queryPieceCarriesSecret(item.name, depth: depth) || queryPieceCarriesSecret(item.value ?? "", depth: depth) {
                return true
            }
        }
        return false
    }

    private static func queryTextCarriesSecret(_ query: String, depth: Int) -> Bool {
        let pass = revealedDecode(query)
        if pass.stoppedEarly { return true }
        let decoded = pass.text.replacingOccurrences(of: "\\", with: "/")
        // A raw `&`, `#`, or `?` inside `user:password@host` must be seen before the split.
        if containsUserinfoSpelling(decoded) || pathSegmentCarriesToken(decoded) { return true }
        for part in query.split(separator: "&", omittingEmptySubsequences: false) {
            let text = String(part)
            if let equals = text.firstIndex(of: "=") {
                let name = String(text[..<equals])
                let value = String(text[text.index(after: equals)...])
                if queryPieceCarriesSecret(name, depth: depth) || queryPieceCarriesSecret(value, depth: depth) { return true }
            } else if queryPieceCarriesSecret(text, depth: depth) {
                return true
            }
        }
        return false
    }

    static func isMaterialSeparator(_ character: Character) -> Bool {
        character == "/" || character == "?" || character == "#" || character == "&" || character == "\\" || character.isWhitespace
    }

    /// A secret named inline — `X-Api-Key: hunter2`, `{"password":"hunter2"}` —
    /// where the generic token shape alone would miss a short value.
    public static func namedValueCarriesSecret(_ value: String) -> Bool {
        for separator in [":", "="] {
            guard let at = value.firstIndex(of: Character(separator)) else { continue }
            let name = value[..<at]
            let rest = value[value.index(after: at)...]
            let trimmed = rest.trimmingCharacters(in: CharacterSet(charactersIn: " \t\"',}"))
            if isSecretName(String(name)), trimmed.isEmpty == false, isReference(trimmed) == false { return true }
        }
        return false
    }

    /// A value `rv mcp list` must not print: a refused-secret argument, a
    /// path or URL carrying one, or userinfo in any spelling.
    public static func valueCarriesSecret(_ value: String) -> Bool {
        if argumentCarriesRefusedSecret(value) || pathCarriesSecret(value) || containsUserinfoSpelling(value) {
            return true
        }
        return value.contains("://") && url(value).leaked
    }

    /// Args with credentials masked, plus what was masked (flag names or positions).
    public static func args(_ args: [String]) -> (shown: [String], credentials: [String]) {
        var shown: [String] = []
        var credentials: [String] = []
        var maskNext: String?
        for (index, arg) in args.enumerated() {
            if let flag = maskNext, arg.hasPrefix("-") == false {
                shown.append(mask)
                credentials.append(flag)
                maskNext = nil
                continue
            }
            maskNext = nil
            if arg.hasPrefix("-") {
                let body = arg.drop { $0 == "-" }
                if let equals = body.firstIndex(of: "=") {
                    let flag = String(arg[arg.startIndex..<equals])
                    let value = String(body[body.index(after: equals)...])
                    if isSecretName(String(body[..<equals])) || looksLikeToken(value) || valueCarriesSecret(value) {
                        shown.append(flag + "=" + mask)
                        credentials.append(flag)
                        continue
                    }
                } else if isSecretName(String(body)) {
                    maskNext = arg
                    shown.append(arg)
                    continue
                } else if looksLikeToken(String(body)) || valueCarriesSecret(arg) || namedValueCarriesSecret(arg) {
                    // An attached short-flag value (`-a<token>`) has no `=` to split on.
                    shown.append(mask)
                    credentials.append(arg)
                    continue
                }
                shown.append(arg)
            } else if arg.contains("://") {
                let (display, leaked) = url(arg)
                shown.append(display)
                if leaked { credentials.append("argument \(index + 1) URL") }
            } else if looksLikeToken(arg) || valueCarriesSecret(arg) || namedValueCarriesSecret(arg) {
                shown.append(mask)
                credentials.append("argument \(index + 1)")
            } else {
                shown.append(arg)
            }
        }
        return (shown, credentials)
    }

    /// `scheme://host[:port]`, with `/…` when a path or query was dropped.
    /// `leaked` when the URL carries userinfo, a fragment, a token path, or a
    /// query value that is itself a secret or a URL carrying one.
    public static func url(_ raw: String) -> (display: String, leaked: Bool) {
        guard let components = URLComponents(string: raw), let scheme = components.scheme, let host = components.host else {
            return ("<url>", looksLikeToken(raw) || urlCarriesSecret(raw))
        }
        let hostLeaked = hostCarriesSecret(host)
        var display = hostLeaked ? "\(scheme)://…" : "\(scheme)://\(host)"
        if let port = components.port { display += ":\(port)" }
        let path = components.percentEncodedPath
        if (path.isEmpty == false && path != "/") || components.percentEncodedQuery != nil {
            display += "/…"
        }
        let encodedQuery = components.percentEncodedQuery ?? rawQuery(raw)
        let queryLeak = queryCarriesSecret(encoded: encodedQuery, items: components.queryItems)
            || rawQuery(raw).map { queryCarriesSecret(encoded: $0, items: nil) } == true
        let credential = components.user != nil || components.password != nil || components.fragment != nil
        return (display, credential || hostLeaked || queryLeak || pathCarriesSecret(path) || authorityCarriesPassword(raw))
    }

    /// Names of env vars or headers that hold a literal credential.
    /// Deliberately name/token-based only: a URL with userinfo stays a
    /// literal the trust review shows for signing, not a silent secret.
    public static func literalCredentials(_ values: [String: String]) -> [String] {
        values.compactMap { name, value in
            guard value.isEmpty == false, isReference(value) == false else { return nil }
            return isSecretName(name) || looksLikeToken(value) ? name : nil
        }.sorted()
    }
}
