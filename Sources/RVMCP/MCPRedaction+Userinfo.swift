import Foundation

extension MCPRedaction {
    /// Repeated percent-decode, then treat `\` as `/`.
    public static func slashNormalized(_ value: String) -> String {
        repeatedDecode(value).replacingOccurrences(of: "\\", with: "/")
    }

    /// `user:password@host`, including an empty user (`:password@host`) and a
    /// path segment that is only that spelling.
    public static func containsUserinfoSpelling(_ text: String) -> Bool {
        // `%%0040` is `@` only after a strip joins `%` to `40`. A nested scheme in a path or query uses that `@`.
        let decoded = revealedDecode(text)
        if decoded.stoppedEarly { return true }
        if colonThenAt(decoded.text) { return true }
        for piece in decoded.text.split(whereSeparator: isMaterialSeparator) {
            guard let at = indexOfAtSign(piece), at > piece.startIndex else { continue }
            let userinfo = piece[..<at]
            guard let colon = userinfo.firstIndex(of: ":"), colon < at else { continue }
            return true
        }
        return false
    }

    /// `http`, `https`, `wss`, and `postgres` followed by `://`. `user://` is not one of these.
    private static let authoritySchemes: Set<String> = ["http", "https", "wss", "postgres"]

    /// `:password@host` and `user:password@host`. The password may contain `&`,
    /// `#`, `?`, a space, a slash, or start with `@`. Two slashes are userinfo
    /// unless they are the leading `http`, `https`, `wss`, or `postgres` scheme.
    /// A later copy of those names, including inside a path, is not a scheme.
    private static func colonThenAt(_ decoded: String) -> Bool {
        var index = decoded.startIndex
        while index < decoded.endIndex {
            if decoded[index] == ":" {
                if knownSchemeSlash(decoded, colon: index) == false {
                    let atStart = index == decoded.startIndex
                    let afterSlash = index > decoded.startIndex && decoded[decoded.index(before: index)] == "/"
                    let afterUser = usernameEnds(decoded, at: index)
                    if atStart || afterSlash || afterUser {
                        let after = decoded.index(after: index)
                        if after < decoded.endIndex, indexOfAtSign(decoded[after...]) != nil {
                            return true
                        }
                    }
                }
            }
            index = decoded.index(after: index)
        }
        return false
    }

    /// The leading `http://`, `https://`, `wss://`, or `postgres://` only.
    /// The same spelling later in a path is userinfo. `user://` is not a scheme.
    /// A second slash that came from `%2F` or `\` is `//` only after normalization.
    private static func knownSchemeSlash(_ text: String, colon: String.Index) -> Bool {
        let after = text.index(after: colon)
        guard after < text.endIndex, text[after] == "/" else { return false }
        let second = text.index(after: after)
        guard second < text.endIndex, text[second] == "/" else { return false }
        var start = colon
        while start > text.startIndex {
            let previous = text.index(before: start)
            if text[previous].isLetter { start = previous } else { break }
        }
        guard start == text.startIndex, start < colon else { return false }
        return authoritySchemes.contains(text[start..<colon].lowercased())
    }

    /// A letter run immediately before `://` is `http`, `https`, `wss`, or `postgres`.
    /// The run may follow `=` on `--cwd=`, so the scheme does not have to start the value.
    /// A digit stops the walk, and that tail is not a scheme: `1234https://` stays one token.
    /// A separator the join drops, including `.`, U+00A8, and a box drawing, does not hide that digit.
    /// A format Prepend or a combining mark glued to that digit is still that number,
    /// including an alphabetic mark, U+0E33, U+0EB3, or an emoji modifier. A grapheme extender
    /// such as U+FF9E does not hide `-` or `_`. A C1 control between the digit and the
    /// scheme does not hide the digit. U+0085 is whitespace and already does not.
    /// `-` and `_` do not hide it. A letter before that hyphen is not a scheme either.
    /// They stay attached for prefix matching. U+0020 stays, so a space between `:` and `/` is still not `://`.
    private static func hasAuthorityScheme(_ decoded: String) -> Bool {
        var index = decoded.startIndex
        while let range = decoded[index...].range(of: "://") {
            var schemeStart = range.lowerBound
            while schemeStart > decoded.startIndex {
                let previous = decoded.index(before: schemeStart)
                if decoded[previous].isLetter { schemeStart = previous } else { break }
            }
            var boundary = schemeStart
            var sawHyphen = false
            while boundary > decoded.startIndex {
                let previous = decoded.index(before: boundary)
                let character = decoded[previous]
                if boundaryScalars(character).isEmpty {
                    boundary = previous
                } else if isHyphenBoundary(character) {
                    sawHyphen = true
                    boundary = previous
                } else {
                    break
                }
            }
            let precededByNumber = boundary > decoded.startIndex
                && characterLeavesANumber(decoded[decoded.index(before: boundary)])
            let scheme = decoded[schemeStart..<range.lowerBound].lowercased()
            if sawHyphen == false, precededByNumber == false, authoritySchemes.contains(scheme) {
                return true
            }
            index = range.upperBound
        }
        return false
    }

    /// Scalars that still decide the scheme boundary. Join-dropped scalars and grapheme
    /// extenders are ignored, so a digit or a hyphen can sit under U+0345, U+FF9E, or U+1F3FB.
    /// U+FF9E stays in the prefix join. It is only ignored here and in the scheme token.
    private static func boundaryScalars(_ character: Character) -> [Unicode.Scalar] {
        character.unicodeScalars.filter { scalar in
            joinDrops(scalar) == false && scalar.properties.isGraphemeExtend == false
        }
    }

    /// Mn, Mc, or Me, including an alphabetic one such as U+0345 or U+0903.
    /// U+FF9E is a modifier letter, not one of these, and stays in the prefix join.
    static func nonLetterMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default:
            return false
        }
    }

    /// `-` or `_`, including a variation selector, a Prepend, or an accent in the same character.
    private static func isHyphenBoundary(_ character: Character) -> Bool {
        let kept = boundaryScalars(character)
        return kept.isEmpty == false && kept.allSatisfy { $0.value == 0x2D || $0.value == 0x5F }
    }

    /// Digits that remain after join-dropped scalars and non-letter marks are still a number.
    /// A format Prepend or U+0308 glued to `4` is one character whose first scalar is not numeric.
    private static func characterLeavesANumber(_ character: Character) -> Bool {
        let kept = boundaryScalars(character)
        return kept.isEmpty == false && kept.allSatisfy { $0.properties.numericType != nil }
    }

    private static func usernameEnds(_ text: String, at colon: String.Index) -> Bool {
        guard colon > text.startIndex else { return false }
        return text[text.index(before: colon)] != "/"
    }

    /// A host label that is a token, or userinfo percent-decoded into the host.
    /// `%40` stays inside the host for `URLComponents`, so `password@host` never sets `user`.
    public static func hostCarriesSecret(_ host: String) -> Bool {
        let decoded = repeatedDecode(host)
        if decoded.contains("@") { return true }
        if containsUserinfoSpelling(decoded) { return true }
        return pathSegmentCarriesToken(decoded)
    }

    /// `https://password@host` after percent-decode, including `%40` and an encoded leading scheme.
    /// `https://user:password@host` is not this shape and stays visible on a non-secret flag.
    public static func authorityCarriesPassword(_ text: String) -> Bool {
        passwordSitsInAuthority(text)
    }

    /// A path with a token segment, a decoded `#` token, a backslash token, or `user:secret@`.
    public static func pathCarriesSecret(_ path: String) -> Bool {
        let decoded = revealedDecode(path)
        if decoded.stoppedEarly { return true }
        let normalized = decoded.text.replacingOccurrences(of: "\\", with: "/")
        if containsUserinfoSpelling(normalized) { return true }
        return normalized.split(whereSeparator: { $0 == "/" || $0 == "#" }).contains { segment in
            let text = String(segment)
            return pathSegmentCarriesToken(text) || containsUserinfoSpelling(text)
        }
    }

    /// A query name or value: token, `.ghp_…`, `ghp_… x`, userinfo, or a nested URL.
    public static func queryPieceCarriesSecret(_ value: String, depth: Int = 0) -> Bool {
        if value.isEmpty { return false }
        let decoded = slashNormalized(value)
        if isSecretName(decoded) || looksLikeToken(decoded) || pathSegmentCarriesToken(decoded) { return true }
        if containsUserinfoSpelling(decoded) || pathCarriesSecret(decoded) { return true }
        return urlCarriesSecret(decoded, depth: depth + 1)
    }

    /// Protocol-relative `//user:pass@host`, or a path segment that is a token.
    /// A bare token (`ctx7sk-…`, `sk-…`) is not a path: import stores it as a
    /// keychain reference. A `postgres://user:pass@…` flag value is not this
    /// case either; the review shows it.
    public static func argumentCarriesRefusedSecret(_ arg: String) -> Bool {
        var candidates = [arg]
        if arg.hasPrefix("-") {
            let body = arg.drop { $0 == "-" }
            if let equals = body.firstIndex(of: "=") {
                candidates.append(String(body[body.index(after: equals)...]))
            }
        }
        for candidate in candidates {
            let pass = revealedDecode(candidate)
            if pass.stoppedEarly { return true }
            let decoded = pass.text.replacingOccurrences(of: "\\", with: "/")
            if decoded.hasPrefix("//"), containsUserinfoSpelling(decoded) || urlCarriesSecret(decoded) { return true }
            // `/:password@host` and `user:password@host` are not scheme URLs.
            // Authority userinfo on `postgres://user:pass@…` still stays, so the
            // review can show it. Path userinfo and a later `://` do not.
            // The raw spelling keeps `%2F` inside the user. The revealed spelling is what
            // `%%0040`, `%%002F`, and a tab hidden in `%00` become.
            if argumentUserinfoIsRefused(decoded) || passwordSitsInAuthority(candidate) || passwordSitsInAuthority(pass.text) {
                return true
            }
            if let query = rawQuery(decoded), queryCarriesSecret(encoded: query, items: nil) { return true }
            // A ctx7sk-, sk-, or ghp_ prefix returns before `/` or `#`. Decode
            // first. A prefix that also carries a path, fragment, userinfo, or
            // another secret is not stored. A bare token is ${secret:NAME}.
            // An encoded token the raw spelling would copy in the clear is refused.
            // A separator, a spacing mark, or other hidden break joins one `ghp_`.
            // The prefix count stays 1, so the join runs before it. U+0020 stays,
            // and two intact prefixes with a space between them are still two.
            // Joining `:`, `/`, `@`, and `.` inside a visible `user:password` URL
            // can leave a port or path digits that look like one token. That URL
            // contains `@` and is still written. A known scheme with no `@`
            // (`https://host:8080/hook`, `postgres://host:5432/app`,
            // `https://host/hook1234`) is still written too. A non-prefix token
            // split only by `://` has no known scheme and is still refused.
            // A mark inside `ghp_` has no scheme and is still refused.
            // `joined` keeps U+FF9E, so `g` plus that mark does not become `ghp_` here.
            // The scheme token drops the extender. A hyphen or a digit under it is the
            // same token the env strip already refuses. U+0020 stays in both.
            let joined = textJoiningHiddenBreaks(decoded)
            if secretPrefixCount(joined) >= 2 { return true }
            if joined != decoded, containsEmbeddedPrefix(joined) { return true }
            let keepsJoinedPort = decoded.contains("://")
                && (decoded.contains("@") || hasAuthorityScheme(decoded))
            let tokenJoined = textJoiningSchemeMarks(decoded)
            if tokenJoined != decoded, keepsJoinedPort == false, looksLikeToken(tokenJoined) { return true }
            if looksLikeToken(decoded) {
                if hidesAnotherSecret(decoded) || looksLikeToken(candidate) == false { return true }
                continue
            }
            if decoded.split(whereSeparator: { $0 == "/" || $0 == "#" }).contains(where: { pathSegmentCarriesToken(String($0)) }) {
                return true
            }
        }
        return false
    }

    /// Path userinfo is refused. A plain `postgres://user:password@host` stays visible.
    /// `user://`, a password that starts with `/` or `@`, and path userinfo do not.
    /// A nested scheme may use `\` for its slash, and an earlier `@` must not hide a later one.
    static func argumentUserinfoIsRefused(_ decoded: String) -> Bool {
        let decoded = decoded.replacingOccurrences(of: "\\", with: "/")
        guard containsUserinfoSpelling(decoded) else { return false }
        guard let restStart = schemeAuthorityStart(decoded) else { return true }
        let rest = decoded[restStart...]
        var index = rest.startIndex
        while let at = indexOfAtSign(rest[index...]) {
            let before = rest[..<at]
            if schemeSlashIgnoringLineBreaks(before) || before.hasSuffix(":") { return true }
            index = rest.index(after: at)
        }
        guard let slash = rest.firstIndex(of: "/") else { return false }
        return containsUserinfoSpelling(String(rest[slash...]))
    }

    /// `:/` with a tab, LF, CR, or CR+LF between the colon and the slash.
    /// CR+LF is one `Character`, so the skip reads its scalars. U+0020 stays and still separates them.
    private static func schemeSlashIgnoringLineBreaks(_ text: Substring) -> Bool {
        var index = text.startIndex
        while let colon = text[index...].firstIndex(of: ":") {
            var next = text.index(after: colon)
            while next < text.endIndex, isLineBreakGap(text[next]) {
                next = text.index(after: next)
            }
            if next < text.endIndex, text[next] == "/" { return true }
            index = text.index(after: colon)
        }
        return false
    }

    /// Tab, LF, CR, or the CR+LF grapheme. U+0020 is not one of these.
    private static func isLineBreakGap(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        guard scalars.isEmpty == false else { return false }
        return scalars.allSatisfy { $0.value == 0x09 || $0.value == 0x0A || $0.value == 0x0D }
    }

    /// The authority of a leading `http://`, `https://`, `wss://`, or `postgres://` is
    /// `password@host`. `knownSchemeSlash` skips that one colon, so the user check never
    /// sees it. `user:password@host` still has a colon in the user part and is not this case.
    /// An encoded `/`, `\`, `?`, or `#` is still inside the user when `@` comes later: a raw
    /// delimiter ends the authority, and `host/@path` does not. `:password@host` is an empty user.
    static func passwordSitsInAuthority(_ text: String) -> Bool {
        if rawUserinfoIsPassword(text) { return true }
        let pass = revealedDecode(text)
        if pass.text != text || pass.stoppedEarly {
            let revealed = pass.text.replacingOccurrences(of: "\\", with: "/")
            if rawUserinfoIsPassword(pass.text) || decodedPasswordSitsInAuthority(revealed) { return true }
            // An unfinished decode in a path is still a secret, but it is not this authority.
            return false
        }
        return decodedPasswordSitsInAuthority(slashNormalized(text))
    }

    /// Userinfo bounded by a raw `/`, `?`, or `#`. A raw `\` stays in the user: curl and Python
    /// keep it there, and Node drops a leading `\`. Extra `/` or `\` after the scheme, and a tab,
    /// LF, CR, or CR+LF in front of those, are still the scheme. An empty first `@` stays in the user.
    /// Percent-encoded delimiters stay in the user.
    private static func rawUserinfoIsPassword(_ text: String) -> Bool {
        let body = authorityBody(text)
        guard let schemeEnd = rawSchemeEnd(body) else { return false }
        var index = skipExtraAuthorityMarks(body, from: schemeEnd)
        let userStart = index
        while index < body.endIndex {
            if body[index] == "%", let after = indexAfterPercentEscape(body, index) {
                index = after
                continue
            }
            let character = body[index]
            if isAtSign(character) {
                let user = body[userStart..<index]
                if userinfoIsPasswordOnly(user) { return true }
                if user.isEmpty {
                    index = body.index(after: index)
                    continue
                }
                return false
            }
            if character == "/" || character == "?" || character == "#" { return false }
            index = body.index(after: index)
        }
        return false
    }

    /// `/`, `\`, or a tab, LF, CR, or CR+LF glued to the scheme. Node drops those and still reads the user.
    /// CR+LF is one `Character`. U+0020 is not one of these.
    private static func isExtraAuthorityMark(_ character: Character) -> Bool {
        character == "/" || character == "\\" || isLineBreakGap(character)
    }

    private static func skipExtraAuthorityMarks(_ text: Substring, from index: String.Index) -> String.Index {
        var index = index
        while index < text.endIndex, isExtraAuthorityMark(text[index]) {
            index = text.index(after: index)
        }
        return index
    }

    /// `password@host`, `:password@host`, or a tab, LF, CR, or CR+LF in front of that colon.
    /// `user:password@host` and a space or VT in front of the colon stay visible.
    private static func userinfoIsPasswordOnly(_ user: Substring) -> Bool {
        guard user.isEmpty == false else { return false }
        var index = user.startIndex
        while index < user.endIndex, isLineBreakGap(user[index]) {
            index = user.index(after: index)
        }
        let rest = user[index...]
        if rest.first == ":" { return true }
        return rest.contains(":") == false
    }

    private static func authorityBody(_ text: String) -> Substring {
        if text.hasPrefix("-"), let equals = text.firstIndex(of: "=") {
            return text[text.index(after: equals)...]
        }
        return Substring(text)
    }

    /// `scheme://`, `scheme:/\`, or `scheme:%2F%2F` at the start of the authority body.
    /// A `\` in the second slash is still the scheme. Node rewrites it to `/`.
    private static func rawSchemeEnd(_ body: Substring) -> String.Index? {
        for scheme in authoritySchemes {
            guard let schemeEnd = body.index(body.startIndex, offsetBy: scheme.count, limitedBy: body.endIndex),
                schemeEnd < body.endIndex,
                body[body.startIndex..<schemeEnd].lowercased() == scheme,
                body[schemeEnd] == ":"
            else { continue }
            let afterColon = body.index(after: schemeEnd)
            if let end = rawSlashPairEnd(body, afterColon) { return end }
        }
        return nil
    }

    /// Two scheme slashes. Each one may be `/`, `\`, or `%2F`.
    private static func rawSlashPairEnd(_ body: Substring, _ index: String.Index) -> String.Index? {
        guard let first = indexAfterSchemeSlash(body, index) else { return nil }
        return indexAfterSchemeSlash(body, first)
    }

    private static func indexAfterSchemeSlash(_ body: Substring, _ index: String.Index) -> String.Index? {
        guard index < body.endIndex else { return nil }
        if body[index] == "/" || body[index] == "\\" { return body.index(after: index) }
        return indexAfterEncodedSlash(body, index)
    }

    /// `@`, including an extender after it and a Unicode 15 Prepend scalar glued in front of it.
    /// GB9b keeps Prepend plus `@` as one `Character`, so the first scalar is not U+0040.
    private static func isAtSign(_ character: Character) -> Bool {
        character.unicodeScalars.contains { $0.value == 0x40 }
    }

    private static func indexOfAtSign<S: StringProtocol>(_ text: S) -> String.Index? {
        text.firstIndex(where: isAtSign)
    }

    private static func indexAfterEncodedSlash(_ body: Substring, _ index: String.Index) -> String.Index? {
        guard let end = indexAfterPercentEscape(body, index), body[index..<end].lowercased() == "%2f" else { return nil }
        return end
    }

    private static func indexAfterPercentEscape(_ text: Substring, _ index: String.Index) -> String.Index? {
        guard text[index] == "%" else { return nil }
        guard let first = text.index(index, offsetBy: 1, limitedBy: text.endIndex), first < text.endIndex,
            let second = text.index(first, offsetBy: 1, limitedBy: text.endIndex), second < text.endIndex,
            hexNibble(text[first]) != nil, hexNibble(text[second]) != nil
        else { return nil }
        return text.index(after: second)
    }

    /// Decoded `password@host`, including a delimiter glued to `@`. A raw `host/@path` whose host
    /// has no dot stays visible. `:password@host` is refused here too.
    private static func decodedPasswordSitsInAuthority(_ decoded: String) -> Bool {
        guard let restStart = schemeAuthorityStart(decoded) else { return false }
        let rest = decoded[restStart...]
        var index = skipExtraAuthorityMarks(rest, from: rest.startIndex)
        let userStart = index
        while index < rest.endIndex {
            let character = rest[index]
            if isAtSign(character) {
                let user = rest[userStart..<index]
                if userinfoIsPasswordOnly(user) { return true }
                if user.isEmpty {
                    index = rest.index(after: index)
                    continue
                }
                return false
            }
            if character == "/" || character == "?" || character == "#" {
                var next = rest.index(after: index)
                while next < rest.endIndex, withoutInvisibleBreaks(String(rest[next])).isEmpty {
                    next = rest.index(after: next)
                }
                guard next < rest.endIndex, isAtSign(rest[next]) else { return false }
                let user = rest[..<index]
                let hostStart = rest.index(after: next)
                guard user.isEmpty == false, user.contains(":") == false else { return false }
                let hostEnd = rest[hostStart...].firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
                return rest[hostStart..<hostEnd].contains(".")
            }
            index = rest.index(after: index)
        }
        return false
    }

    /// Index just after `http://`, `https://`, `wss://`, or `postgres://`.
    private static func schemeAuthorityStart(_ decoded: String) -> String.Index? {
        var start = decoded.startIndex
        if decoded.hasPrefix("-"), let equals = decoded.firstIndex(of: "=") {
            start = decoded.index(after: equals)
        }
        guard let range = decoded[start...].range(of: "://") else { return nil }
        let scheme = decoded[start..<range.lowerBound]
        guard authoritySchemes.contains(scheme.lowercased()) else { return nil }
        return range.upperBound
    }
}
