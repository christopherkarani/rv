import Foundation

/// The app a gateway serves, from the `clientInfo.name` it sends: rv's own
/// word for the ones rv knows (`claude`, `codex`), and a short plain form
/// of anything else. The app chooses the text, so it names a caller in the
/// log and never decides anything.
public enum MCPClientName {
    static let maximumLength = 24

    /// Part of a client's own name → the word rv's screens use for it.
    /// Longer names first: `claude-ai` is Claude Desktop, not Claude Code.
    private static let known: [(String, String)] = [
        ("claude-ai", "claude desktop"), ("claude desktop", "claude desktop"), ("claude", "claude"), ("codex", "codex"),
        ("cursor", "cursor"), ("windsurf", "windsurf"), ("gemini", "gemini"), ("opencode", "opencode"),
        ("antigravity", "antigravity"), ("visual studio code", "vscode"), ("vscode", "vscode"),
    ]

    public static func word(_ raw: String) -> String? {
        let lowered = raw.lowercased()
        if let match = known.first(where: { lowered.contains($0.0) }) { return match.1 }
        let plain = String(lowered.unicodeScalars.filter { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || " -_.".unicodeScalars.contains($0)) }
            .map(Character.init)).trimmingCharacters(in: .whitespaces)
        return plain.isEmpty ? nil : String(plain.prefix(maximumLength))
    }
}
