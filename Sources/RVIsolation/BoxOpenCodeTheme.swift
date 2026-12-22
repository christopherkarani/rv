import Foundation
import RVDomain

/// The theme boxed OpenCode draws with: the Mac's. OpenCode 2 reads it from
/// `~/.config/opencode/cli.json` (`{"theme": {"name": ..., "mode": ...}}`);
/// OpenCode 1 kept it in `~/.local/state/opencode/kv.json` (`"theme"`).
/// Without one the box fell back to OpenCode's default theme, which paints
/// its own dark background over every cell, so the terminal's window
/// padding showed as a frame around it (Chris, 19 Dec 2026, Kaku). Only
/// the theme travels: nothing else in either file.
enum BoxOpenCodeTheme {
    static let cliPath = ".config/opencode/cli.json"
    static let legacyStatePath = ".local/state/opencode/kv.json"
    /// Drawn from the terminal's own colours, so it never frames the window.
    static let fallback = "system"

    /// The box's `cli.json`: the Mac's theme name and mode, else ``fallback``.
    static func file(cli: Data?, legacyState: Data?) -> BoxHomeFile? {
        var theme: [String: JSONValue] = ["name": .string(fallback)]
        if let name = name(cli: cli) ?? legacyName(legacyState) {
            theme["name"] = .string(name)
        }
        if let mode = mode(cli: cli) { theme["mode"] = .string(mode) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(JSONValue.object(["theme": .object(theme)])) else { return nil }
        return BoxHomeFile(path: cliPath, contents: data)
    }

    private static func decoded(_ data: Data?) -> JSONValue? {
        data.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
    }

    static func name(cli: Data?) -> String? {
        guard case .object(let theme)? = decoded(cli)?["theme"], case .string(let name)? = theme["name"] else { return nil }
        return isThemeName(name) ? name : nil
    }

    static func mode(cli: Data?) -> String? {
        guard case .object(let theme)? = decoded(cli)?["theme"], case .string(let mode)? = theme["mode"],
            ["system", "dark", "light"].contains(mode)
        else { return nil }
        return mode
    }

    static func legacyName(_ data: Data?) -> String? {
        guard case .string(let name)? = decoded(data)?["theme"] else { return nil }
        return isThemeName(name) ? name : nil
    }

    /// A built-in or custom theme's name: short, letters, digits, `-_.`.
    static func isThemeName(_ name: String) -> Bool {
        (1...64).contains(name.utf8.count)
            && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) }
            && name.first != "."
    }
}
