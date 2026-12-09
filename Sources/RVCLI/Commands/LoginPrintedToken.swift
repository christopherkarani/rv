#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// The token an agent's own sign-in printed (`claude setup-token`), read
/// from what the terminal showed so nobody has to copy and paste it.
/// Fails closed: nothing, or two different candidates, means rv asks for
/// the paste as before.
enum LoginPrintedToken {
    /// The one token after `prefix` in `output`, or nil.
    ///
    /// Terminal output carries colour and cursor sequences, and a long
    /// token can be wrapped onto following lines. A wrapped tail is joined
    /// only while the next line holds nothing but token characters, so the
    /// sentence after the token ("Store this token securely") never is.
    static func find(prefix: String, in output: Data) -> String? {
        let text = plain(String(decoding: output, as: UTF8.self))
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var found = Set<String>()
        for (index, line) in lines.enumerated() {
            var rest = Substring(line)
            while let range = rest.range(of: prefix) {
                var token = String(rest[range.lowerBound...].prefix(while: isTokenCharacter))
                let endsLine = rest[range.lowerBound...].allSatisfy(isTokenCharacter)
                var next = index + 1
                if endsLine {
                    while next < lines.count {
                        let candidate = lines[next].trimmingCharacters(in: .whitespaces)
                        guard candidate.isEmpty == false, candidate.allSatisfy(isTokenCharacter) else { break }
                        token += candidate
                        next += 1
                    }
                }
                // A cut-off token (a frame or a narrow box around it) is
                // shorter than any real one: it falls back to the paste.
                if token.count >= minimumLength { found.insert(token) }
                rest = rest[range.upperBound...]
            }
        }
        // The same token printed twice (the token line and an `export`
        // line) is one token; a wrapped and an unwrapped copy that disagree
        // are not.
        guard found.count == 1 else {
            let longest = found.max { $0.count < $1.count }
            guard let longest, found.allSatisfy({ longest.hasPrefix($0) }) else { return nil }
            return longest
        }
        return found.first
    }

    /// Claude's setup tokens run past 100 characters.
    static let minimumLength = 90

    private static func isTokenCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "-" || character == "_")
    }

    /// Text with ANSI escape sequences (CSI, OSC, two-byte escapes) and
    /// carriage returns removed.
    static func plain(_ text: String) -> String {
        var result = ""
        var iterator = text.unicodeScalars.makeIterator()
        while let scalar = iterator.next() {
            switch scalar {
            case "\u{1B}":
                guard let kind = iterator.next() else { return result }
                if kind == "[" {
                    while let byte = iterator.next(), !(0x40...0x7E).contains(byte.value) {}
                } else if kind == "]" {
                    var previous: Unicode.Scalar?
                    while let byte = iterator.next() {
                        if byte == "\u{07}" || (previous == "\u{1B}" && byte == "\\") { break }
                        previous = byte
                    }
                }
            case "\r":
                continue
            default:
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}

#if canImport(Darwin)
/// Runs a command on a terminal of its own through `/usr/bin/script`,
/// which relays this terminal (raw mode, size, signals) and keeps a copy of
/// what the command showed. The copy lives in an owner-only folder for the
/// length of the sign-in, is read once, overwritten and removed; the
/// token's home is the Keychain. Nil when `script` is unavailable.
enum LoginCapturedRun {
    static func run(path: String, arguments: [String], environment: [String: String]) -> (status: Int32, output: Data)? {
        let script = "/usr/bin/script"
        guard access(script, X_OK) == 0 else { return nil }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-signin-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else { return nil }
        let copy = directory.appendingPathComponent("terminal").path
        defer {
            if let size = (try? FileManager.default.attributesOfItem(atPath: copy))?[.size] as? Int,
                let handle = FileHandle(forWritingAtPath: copy)
            {
                handle.write(Data(count: size))
                try? handle.close()
            }
            _ = unlink(copy)
            _ = rmdir(directory.path)
        }
        // -q: no start and end banners.
        guard let status = LoginForegroundSpawn.run(
            path: script, arguments: ["-q", copy, path] + arguments, environment: environment)
        else { return nil }
        return (status, FileManager.default.contents(atPath: copy) ?? Data())
    }
}
#endif
