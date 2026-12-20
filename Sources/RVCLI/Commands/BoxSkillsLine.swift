import Foundation
import RVDomain
import RVFileStore
import RVIsolation
import RVTheme

/// The box start's one dim line for skills that stay on the Mac, too
/// large for a box (20 Dec 2026: skills were left out without a word).
/// Said once per set of skills, like the MCP "off in boxes" line.
enum BoxSkillsLine {
    static let shownFileName = "box-skills-left-out.json"

    static func text(_ names: [String], palette: Palette) -> String? {
        guard names.isEmpty == false else { return nil }
        let shown = names.prefix(3).map { DisplayedText.field($0) }.joined(separator: ", ")
            + (names.count > 3 ? " and \(names.count - 3) more" : "")
        let words = names.count == 1 ? "skill stays" : "skills stay"
        let line = "  \(shown) \(words) on your Mac · too large for a box"
        return (palette.colorsEnabled ? "\(palette.muted)\(line)\(palette.reset)" : line) + "\n"
    }

    /// The line for this start, or nil when it was said for this same set.
    static func once(agent: BoxAgentLogin, hostHome: String, configDirectory: URL, palette: Palette) -> String? {
        let names = BoxSkillStaging.tooLarge(agent, hostHome: hostHome)
        let shownURL = configDirectory.appendingPathComponent(shownFileName, isDirectory: false)
        guard Set(names) != BoxMCPPickup.readDeclined(shownURL) else { return nil }
        if let data = try? JSONEncoder().encode(names.sorted()) { _ = OwnerOnlyFile.write(data, to: shownURL) }
        return text(names, palette: palette)
    }
}
