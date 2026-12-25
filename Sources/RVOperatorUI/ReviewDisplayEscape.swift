import RVDomain

/// Escapes untrusted display strings for the trusted review surface.
///
/// Rendering is literal by construction (SwiftUI `Text(verbatim:)` — no
/// Markdown, no HTML, no markup engine), so markup-like content has nothing
/// to exploit. What remains dangerous is layout/structure spoofing:
/// newlines and tabs that fake extra rows, control characters, bidi
/// controls that reorder text (e.g. `evil\u{202E}txt.exe`), and characters
/// that render as nothing or as a plain space. Each is replaced by a
/// visible escape, chosen by the same rule as the Touch ID prompt
/// (`DisplayedText.needsApprovalEscape`). A backslash already in the text
/// is doubled, so two different values never read the same. Nothing is
/// truncated: the UI renders full values (scrolling) and selects text on
/// demand.
public enum ReviewDisplayEscape: Sendable {
    /// Visible escape of one string. Escape a value once: a second pass
    /// doubles the backslashes the first one wrote.
    public static func escape(_ raw: String) -> String {
        escaped(raw, quoted: false)
    }

    /// Every argument in its own quotes, already escaped, so the reader
    /// sees where one ends and the next begins. No arguments is an empty
    /// string; one empty argument is `""`.
    public static func arguments(_ arguments: [String]) -> String {
        arguments.map { "\"" + escaped($0, quoted: true) + "\"" }.joined(separator: " ")
    }

    private static func escaped(_ raw: String, quoted: Bool) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0x5C:
                out += "\\\\"
            case 0x22 where quoted:
                out += "\\\""
            case 0x0A:
                out += "\\n"
            case 0x0D:
                out += "\\r"
            case 0x09:
                out += "\\t"
            default:
                if DisplayedText.needsApprovalEscape(scalar) {
                    out += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out
    }
}
