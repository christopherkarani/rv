import Foundation
import RVIsolation
import RVDomain

/// The skills that stay on the Mac, too large for a box (20 Dec 2026:
/// skills were left out without a word). Said once per set of skills,
/// under Ready (``BoxLeftOut``).
enum BoxSkillsLine {
    static let shownFileName = "box-skills-left-out.json"

    static func note(_ kept: [BoxSkillStaging.Kept]) -> BoxLeftOut? {
        guard kept.isEmpty == false else { return nil }
        let names = kept.map { $0.users > 0 ? "\(DisplayedText.field($0.name)) (and \($0.users) using it)" : DisplayedText.field($0.name) }
        let stays = kept.count == 1 && kept[0].users == 0 ? "it stays" : "they stay"
        return BoxLeftOut(name: BoxLeftOut.listed(names), why: "too large, \(stays) on your Mac")
    }

    /// The note for this start, or nil when it was said for this same set.
    static func once(agent: BoxAgentLogin, hostHome: String, configDirectory: URL) -> BoxLeftOut? {
        once(BoxSkillStaging.tooLarge(agent, hostHome: hostHome), configDirectory: configDirectory)
    }

    static func once(_ kept: [BoxSkillStaging.Kept], configDirectory: URL) -> BoxLeftOut? {
        let names = Set(kept.map { "\($0.name):\($0.users)" })
        let shownURL = configDirectory.appendingPathComponent(shownFileName, isDirectory: false)
        guard names != BoxMCPPickup.readDeclined(shownURL), var note = note(kept) else { return nil }
        note.said = BoxLeftOut.Said(url: shownURL, names: names)
        return note
    }
}
