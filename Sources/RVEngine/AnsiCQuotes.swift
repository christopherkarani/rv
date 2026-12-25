import RVDomain

/// `command` with each `$'…'` word part written as the single-quoted text
/// bash makes of it: `sed -E $'s/\x1b\\[[0-9;]*m//g' f` reads as
/// `sed -E 's/<ESC>\[[0-9;]*m//g' f`. Readers that do not decode ANSI-C
/// quoting saw a `$` (a dynamic word) and escapes, which kept literal
/// assignments from resolving and read the write beside it as unknown.
///
/// Only escapes that make one ASCII byte are decoded (`\\ \' \" \? \a \b
/// \e \E \f \n \r \t \v`, and `\xH`/`\xHH`/`\N`…`\NNN` only for a control
/// byte, never NUL: a numeric escape spelling a printable character is
/// how a word gets hidden, so it stays opaque); anything else (`\c`, `\u`, a byte past ASCII) leaves the whole
/// command as written. So does a heredoc, a backquote, a `$(` or `${`
/// inside double quotes (quoting this scan does not nest), or a quote that
/// never closes. A `'` in the decoded text is written `'\''`.
public func resolvingAnsiCQuotes(_ command: ShellCommand) -> ShellCommand {
    let raw = command.rawValue
    guard raw.contains("$'"), raw.contains("<<") == false, raw.contains("`") == false,
          let spelled = ansiCRespelled(Array(raw.utf8))
    else { return command }
    return ShellCommand(rawValue: spelled)
}

private func ansiCRespelled(_ bytes: [UInt8]) -> String? {
    let single = UInt8(ascii: "'"), double = UInt8(ascii: "\""), backslash = UInt8(ascii: "\\")
    let dollar = UInt8(ascii: "$")
    var out: [UInt8] = []
    out.reserveCapacity(bytes.count)
    var inSingle = false, inDouble = false, changed = false
    var index = 0
    while index < bytes.count {
        let byte = bytes[index]
        if inSingle {
            out.append(byte)
            if byte == single { inSingle = false }
            index += 1
            continue
        }
        if inDouble {
            if byte == dollar, index + 1 < bytes.count, bytes[index + 1] == UInt8(ascii: "(") || bytes[index + 1] == UInt8(ascii: "{") {
                return nil
            }
            if byte == backslash, index + 1 < bytes.count {
                out.append(byte)
                out.append(bytes[index + 1])
                index += 2
                continue
            }
            if byte == double { inDouble = false }
            out.append(byte)
            index += 1
            continue
        }
        if byte == backslash, index + 1 < bytes.count {
            out.append(byte)
            out.append(bytes[index + 1])
            index += 2
            continue
        }
        // `$$` is the shell's pid: the quote after it is a plain one.
        if byte == dollar, index + 1 < bytes.count, bytes[index + 1] == dollar {
            out.append(contentsOf: [dollar, dollar])
            index += 2
            continue
        }
        if byte == dollar, index + 1 < bytes.count, bytes[index + 1] == single {
            guard let (decoded, next) = decodedAnsiC(bytes, from: index + 2) else { return nil }
            out.append(single)
            for value in decoded {
                if value == single {
                    out.append(contentsOf: Array("'\\''".utf8))
                } else {
                    out.append(value)
                }
            }
            out.append(single)
            changed = true
            index = next
            continue
        }
        if byte == single { inSingle = true } else if byte == double { inDouble = true }
        out.append(byte)
        index += 1
    }
    guard changed, inSingle == false, inDouble == false else { return nil }
    return String(decoding: out, as: UTF8.self)
}

/// The bytes of the `$'…'` body that starts at `start`, and the index just
/// past its closing quote; nil for an escape this does not decode, a NUL,
/// a byte past ASCII from an escape, or no closing quote.
private func decodedAnsiC(_ bytes: [UInt8], from start: Int) -> ([UInt8], Int)? {
    var out: [UInt8] = []
    var index = start
    func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
    while index < bytes.count {
        let byte = bytes[index]
        if byte == UInt8(ascii: "'") { return (out, index + 1) }
        guard byte == UInt8(ascii: "\\") else {
            out.append(byte)
            index += 1
            continue
        }
        guard index + 1 < bytes.count else { return nil }
        let escape = bytes[index + 1]
        index += 2
        let simple: [UInt8: UInt8] = [
            UInt8(ascii: "\\"): UInt8(ascii: "\\"), UInt8(ascii: "'"): UInt8(ascii: "'"),
            UInt8(ascii: "\""): UInt8(ascii: "\""), UInt8(ascii: "?"): UInt8(ascii: "?"),
            UInt8(ascii: "a"): 0x07, UInt8(ascii: "b"): 0x08, UInt8(ascii: "e"): 0x1B, UInt8(ascii: "E"): 0x1B,
            UInt8(ascii: "f"): 0x0C, UInt8(ascii: "n"): 0x0A, UInt8(ascii: "r"): 0x0D, UInt8(ascii: "t"): 0x09,
            UInt8(ascii: "v"): 0x0B,
        ]
        if let value = simple[escape] {
            out.append(value)
            continue
        }
        var value = 0
        var count = 0
        if escape == UInt8(ascii: "x") {
            while count < 2, index < bytes.count, let digit = hexValue(bytes[index]) {
                value = value * 16 + Int(digit)
                index += 1
                count += 1
            }
        } else if (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(escape) {
            value = Int(escape - UInt8(ascii: "0"))
            count = 1
            while count < 3, index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(bytes[index]) {
                value = value * 8 + Int(bytes[index] - UInt8(ascii: "0"))
                index += 1
                count += 1
            }
        } else {
            return nil
        }
        // A numeric escape that spells a printable character hides a word
        // (`bash -c $'\x6c\x73'` is `ls`): it stays opaque, as written.
        guard count > 0, value > 0, value < 0x20 || value == 0x7F else { return nil }
        out.append(UInt8(value))
    }
    return nil
}
