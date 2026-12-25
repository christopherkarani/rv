import Foundation

enum SystemdUserTemplate {
    static let rvdPlaceholder = "@RVD_PATH@"
    static let unitName = "dev.rv.evaluate.service"

    static func rendered(rvdPath: String) throws(SetupError) -> String {
        try render(
            try raw(),
            placeholder: rvdPlaceholder,
            with: rvdPath
        )
    }

    private static func raw() throws(SetupError) -> String {
        try decode(PackageResources.dev_rv_evaluate_service)
    }

    private static func decode(_ bytes: [UInt8]) throws(SetupError) -> String {
        guard let text = String(bytes: bytes, encoding: .utf8), text.isEmpty == false else {
            throw SetupError.systemdUnitTemplateMissing
        }
        return text
    }

    private static func render(
        _ raw: String,
        placeholder: String,
        with value: String
    ) throws(SetupError) -> String {
        guard raw.contains(placeholder) else {
            throw SetupError.systemdUnitTemplateMissing
        }
        return raw.replacingOccurrences(of: placeholder, with: try execStartQuoted(value))
    }

    /// One `ExecStart=` word for `path`: double-quoted so a HOME with spaces
    /// stays one argument, with `\` and `"` escaped, `%` doubled so systemd
    /// does not expand it as a specifier, and `$` doubled so it does not
    /// substitute an environment variable. A newline cannot be expressed in a
    /// unit line at all, so it is refused rather than written torn.
    static func execStartQuoted(_ path: String) throws(SetupError) -> String {
        guard path.contains(where: { $0.isNewline }) == false else {
            throw SetupError.systemdUnitWriteFailed
        }
        // Scalar by scalar: a quote with a combining mark after it is one
        // `Character` that equals no quote, and systemd reads bytes.
        var quoted = String.UnicodeScalarView()
        for scalar in path.unicodeScalars {
            switch scalar {
            case "\\", "\"": quoted.append("\\")
            case "%", "$": quoted.append(scalar)
            default: break
            }
            quoted.append(scalar)
        }
        return "\"" + String(quoted) + "\""
    }

    /// The words of an `ExecStart=` value that `execStartQuoted` wrote, one
    /// space between them; nil for anything else.
    static func execStartWords(_ value: Substring) -> [String]? {
        var words: [String] = []
        var rest = value.unicodeScalars
        while true {
            guard rest.popFirst() == "\"" else { return nil }
            var word = String.UnicodeScalarView()
            var closed = false
            while closed == false {
                guard let scalar = rest.popFirst() else { return nil }
                switch scalar {
                case "\"": closed = true
                case "\\":
                    guard let next = rest.popFirst(), next == "\\" || next == "\"" else { return nil }
                    word.append(next)
                case "%", "$":
                    guard rest.popFirst() == scalar else { return nil }
                    word.append(scalar)
                default: word.append(scalar)
                }
            }
            words.append(String(word))
            if rest.isEmpty { return words }
            guard rest.popFirst() == " " else { return nil }
        }
    }
}
