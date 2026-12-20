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

    static func text(_ kept: [BoxSkillStaging.Kept], palette: Palette) -> String? {
        guard kept.isEmpty == false else { return nil }
        let names = kept.map { $0.users > 0 ? "\(DisplayedText.field($0.name)) (and \($0.users) using it)" : DisplayedText.field($0.name) }
        let shown = names.prefix(3).joined(separator: ", ") + (names.count > 3 ? " and \(names.count - 3) more" : "")
        let words = kept.count == 1 && kept[0].users == 0 ? "skill stays" : "skills stay"
        let line = "  \(shown) \(words) on your Mac · too large for a box"
        return (palette.colorsEnabled ? "\(palette.muted)\(line)\(palette.reset)" : line) + "\n"
    }

    /// The line for this start, or nil when it was said for this same set.
    static func once(agent: BoxAgentLogin, hostHome: String, configDirectory: URL, palette: Palette) -> String? {
        let kept = BoxSkillStaging.tooLarge(agent, hostHome: hostHome)
        let names = Set(kept.map { "\($0.name):\($0.users)" })
        let shownURL = configDirectory.appendingPathComponent(shownFileName, isDirectory: false)
        guard names != BoxMCPPickup.readDeclined(shownURL) else { return nil }
        if let data = try? JSONEncoder().encode(names.sorted()) { _ = OwnerOnlyFile.write(data, to: shownURL) }
        return text(kept, palette: palette)
    }
}
