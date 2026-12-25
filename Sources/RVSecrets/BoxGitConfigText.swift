import Foundation

/// Reads the two things a box needs from git config text: the GitHub
/// remote `origin` names, and the user's name and email. Pure.
public enum BoxGitConfigText {
    /// `[remote "origin"] url = …` as a GitHub remote, or nil.
    public static func origin(_ text: String) -> GitHubRemote? {
        value(text, section: "remote \"origin\"", key: "url").flatMap(GitHubRemote.init(remoteURL:))
    }

    public static func identity(_ text: String) -> (name: String?, email: String?) {
        (value(text, section: "user", key: "name"), value(text, section: "user", key: "email"))
    }

    /// The last `key` in `[section]` (git's last-one-wins), unquoted.
    /// Sections are matched case-insensitively by name, subsections exactly.
    static func value(_ text: String, section wanted: String, key wantedKey: String) -> String? {
        var section: String?
        var found: String?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") || line.hasPrefix(";") || line.isEmpty { continue }
            if line.hasPrefix("["), let close = line.firstIndex(of: "]") {
                let inner = line[line.index(after: line.startIndex)..<close].trimmingCharacters(in: .whitespaces)
                if let space = inner.firstIndex(where: \.isWhitespace) {
                    section = inner[..<space].lowercased() + " " + inner[space...].trimmingCharacters(in: .whitespaces)
                } else {
                    section = inner.lowercased()
                }
                continue
            }
            guard section == wanted, let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == wantedKey.lowercased() else { continue }
            guard let value = unquoted(line[line.index(after: equals)...]), value.isEmpty == false, value.count <= 256,
                value.contains("\0") == false
            else { continue }
            found = value
        }
        return found
    }

    /// A value as git reads it: quotes drop, `\"` and `\\` stand for
    /// themselves, and an unquoted `#` or `;` starts a comment. Nil when a
    /// quote never closes or an escape is some other one.
    private static func unquoted(_ raw: Substring) -> String? {
        var value = ""
        /// How much of `value` to keep: not a trailing space outside quotes.
        var kept = 0
        var quoted = false
        var rest = raw.trimmingCharacters(in: .whitespaces)[...]
        while let next = rest.popFirst() {
            switch next {
            case "\"":
                quoted.toggle()
                kept = value.count
                continue
            case "\\":
                guard let escaped = rest.popFirst(), escaped == "\"" || escaped == "\\" else { return nil }
                value.append(escaped)
            case "#" where quoted == false, ";" where quoted == false:
                return String(value.prefix(kept))
            default:
                value.append(next)
                if next.isWhitespace, quoted == false { continue }
            }
            kept = value.count
        }
        return quoted ? nil : String(value.prefix(kept))
    }
}
