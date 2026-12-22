/// What a word expands to when no part of it depends on the environment.
extension ShellSyntax.WordPart {
    /// True for parts whose value depends on the environment, the file
    /// system or another command: parameters, substitutions, arithmetic,
    /// globs, a tilde, and ANSI-C strings whose escapes are not modelled.
    public var isDynamic: Bool {
        switch self {
        case .literal, .singleQuoted, .escaped, .lineContinuation:
            false
        case .ansiC(_, let decoded):
            decoded == nil
        case .doubleQuoted(let parts):
            parts.contains { $0.isDynamic }
        case .brace(let alternatives):
            alternatives.contains { $0.contains { $0.isDynamic } }
        case .parameter, .commandSubstitution, .arithmetic, .processSubstitution, .glob, .tilde:
            true
        }
    }

    /// The text this part contributes when it is static and expands to
    /// exactly that text (a brace expansion does not).
    var staticValue: String? {
        switch self {
        case .literal(let text), .singleQuoted(let text):
            text
        case .doubleQuoted(let parts):
            ShellSyntax.staticText(of: parts)
        case .escaped(let character):
            String(character)
        case .lineContinuation:
            ""
        case .ansiC(_, let decoded):
            decoded
        case .parameter, .commandSubstitution, .arithmetic, .processSubstitution, .brace, .glob, .tilde:
            nil
        }
    }

    /// Quoting that keeps an empty expansion as an argument.
    var keepsEmptyWord: Bool {
        switch self {
        case .singleQuoted, .doubleQuoted, .ansiC: true
        default: false
        }
    }
}

extension ShellSyntax.Word {
    /// The one argument bash passes for this word when every part is static
    /// and it has no brace expansion; nil otherwise.
    public var staticText: String? { ShellSyntax.staticText(of: parts) }

    /// True when any part depends on the environment, the file system or
    /// another command. A word with only braces and quoting is not dynamic.
    public var isDynamic: Bool { parts.contains { $0.isDynamic } }

    /// For a dynamic word naming a program by path (`"$(npm bin)/eslint"`,
    /// `$DIR/rm`), the static text after its last slash: the program's
    /// name. Nil for a static word or when the name itself is dynamic.
    public var dynamicPathBasename: String? {
        isDynamic ? ShellSyntax.staticBasename(parts) : nil
    }

    /// The word as a file pattern: its static text with each unquoted glob
    /// kept as written (`*.*`, `db.*`), or nil when any other part depends
    /// on the environment or a brace expands it.
    public var patternText: String? {
        var text = ""
        for part in parts {
            if case .glob(let glob) = part {
                text += glob
                continue
            }
            guard let value = part.staticValue else { return nil }
            text += value
        }
        return text
    }

    /// True when the word holds an unquoted, unescaped glob.
    public var hasUnquotedGlob: Bool {
        parts.contains { if case .glob = $0 { true } else { false } }
    }

    /// The arguments this static word expands to in `dialect` (brace
    /// expansion in bash and zsh, none in POSIX sh), or nil when the word
    /// is dynamic or expands to more than `max` arguments. An unquoted
    /// expansion that comes out empty is dropped, as bash drops it.
    public func readings(_ dialect: ShellSyntax.Dialect, max: Int) -> [String]? {
        guard isDynamic == false,
              let expanded = ShellSyntax.expand(parts, dialect: dialect, max: max)
        else { return nil }
        return expanded.filter { $0.text.isEmpty == false || $0.keepsEmpty }.map(\.text)
    }
}

extension ShellSyntax {
    static func staticText(of parts: [WordPart]) -> String? {
        var text = ""
        for part in parts {
            guard let value = part.staticValue else { return nil }
            text += value
        }
        return text
    }

    struct Expansion {
        var text: String
        var keepsEmpty: Bool
    }

    static func expand(_ parts: [WordPart], dialect: Dialect, max: Int) -> [Expansion]? {
        var results = [Expansion(text: "", keepsEmpty: false)]
        for part in parts {
            if case .brace(let alternatives) = part, dialect != .posixSh {
                var suffixes: [Expansion] = []
                for alternative in alternatives {
                    guard let expanded = expand(alternative, dialect: dialect, max: max) else { return nil }
                    suffixes += expanded
                }
                // Bash's order: `{a,b}{c,d}` is `ac ad bc bd`.
                var next: [Expansion] = []
                for prefix in results {
                    for suffix in suffixes {
                        next.append(Expansion(text: prefix.text + suffix.text, keepsEmpty: prefix.keepsEmpty || suffix.keepsEmpty))
                        if next.count > max { return nil }
                    }
                }
                results = next
            } else {
                guard let value = posixValue(part) else { return nil }
                let keeps = part.keepsEmptyWord
                results = results.map { Expansion(text: $0.text + value, keepsEmpty: $0.keepsEmpty || keeps) }
            }
        }
        return results
    }

    /// A static part's text with braces left as written (POSIX sh).
    static func posixValue(_ part: WordPart) -> String? {
        guard case .brace(let alternatives) = part else { return part.staticValue }
        var pieces: [String] = []
        for alternative in alternatives {
            var piece = ""
            for inner in alternative {
                guard let value = posixValue(inner) else { return nil }
                piece += value
            }
            pieces.append(piece)
        }
        return "{" + pieces.joined(separator: ",") + "}"
    }

    /// Bash's reading of the text between `$'` and `'`, or nil when an
    /// escape is not modelled or the bytes are not UTF-8. A NUL ends the
    /// string, as it does in bash.
    public static func decodeANSIC(_ raw: [UInt8]) -> String? {
        var out: [UInt8] = []
        var index = 0
        func hexValue(_ byte: UInt8) -> UInt32? {
            switch byte {
            case 0x30...0x39: UInt32(byte - 0x30)
            case 0x41...0x46: UInt32(byte - 0x41 + 10)
            case 0x61...0x66: UInt32(byte - 0x61 + 10)
            default: nil
            }
        }
        func readHex(_ maxDigits: Int) -> UInt32? {
            var value: UInt32 = 0
            var count = 0
            while count < maxDigits, index < raw.count, let digit = hexValue(raw[index]) {
                value = value * 16 + digit
                index += 1
                count += 1
            }
            return count == 0 ? nil : value
        }
        while index < raw.count {
            let byte = raw[index]
            guard byte == UInt8(ascii: "\\"), index + 1 < raw.count else {
                out.append(byte)
                index += 1
                continue
            }
            let escape = raw[index + 1]
            index += 2
            switch escape {
            case UInt8(ascii: "a"): out.append(0x07)
            case UInt8(ascii: "b"): out.append(0x08)
            case UInt8(ascii: "e"), UInt8(ascii: "E"): out.append(0x1B)
            case UInt8(ascii: "f"): out.append(0x0C)
            case UInt8(ascii: "n"): out.append(0x0A)
            case UInt8(ascii: "r"): out.append(0x0D)
            case UInt8(ascii: "t"): out.append(0x09)
            case UInt8(ascii: "v"): out.append(0x0B)
            case UInt8(ascii: "\\"), UInt8(ascii: "'"), UInt8(ascii: "\""), UInt8(ascii: "?"):
                out.append(escape)
            case UInt8(ascii: "0")...UInt8(ascii: "7"):
                var value = UInt32(escape - 0x30)
                var count = 1
                while count < 3, index < raw.count, raw[index] >= 0x30, raw[index] <= 0x37 {
                    value = value * 8 + UInt32(raw[index] - 0x30)
                    index += 1
                    count += 1
                }
                out.append(UInt8(truncatingIfNeeded: value))
            case UInt8(ascii: "x"):
                if let value = readHex(2) {
                    out.append(UInt8(value))
                } else {
                    out.append(contentsOf: [UInt8(ascii: "\\"), escape])
                }
            case UInt8(ascii: "u"), UInt8(ascii: "U"):
                guard let value = readHex(escape == UInt8(ascii: "u") ? 4 : 8) else {
                    out.append(contentsOf: [UInt8(ascii: "\\"), escape])
                    continue
                }
                guard let scalar = Unicode.Scalar(value) else { return nil }
                out.append(contentsOf: Array(String(Character(scalar)).utf8))
            case UInt8(ascii: "c"):
                guard index < raw.count, raw[index] < 0x80 else { return nil }
                out.append(raw[index] & 0x1F)
                index += 1
            default:
                out.append(contentsOf: [UInt8(ascii: "\\"), escape])
            }
        }
        if let nul = out.firstIndex(of: 0) {
            out.removeSubrange(nul...)
        }
        let text = String(decoding: out, as: UTF8.self)
        return text.utf8.elementsEqual(out) ? text : nil
    }
}
