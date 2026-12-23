import Foundation
import RVIsolation
import RVTheme
import Testing

@testable import RVCLI

/// What a box starts without is said once, under Ready.
@Suite("rv box names what stays out of the box")
struct BoxSkillsLineTests {
    private func kept(_ name: String, _ users: Int = 0) -> BoxSkillStaging.Kept { .init(name: name, users: users) }

    @Test func skillsAreNamedAndNothingWhenNone() {
        #expect(BoxSkillsLine.note([]) == nil)
        #expect(BoxSkillsLine.note([kept("synced")]) == BoxLeftOut(name: "synced", why: "too large, it stays on your Mac"))
        #expect(BoxSkillsLine.note([kept("gstack", 57)])
            == BoxLeftOut(name: "gstack (and 57 using it)", why: "too large, they stay on your Mac"))
        #expect(BoxSkillsLine.note(["a", "b", "c", "d", "e"].map { kept($0) })?.name == "a, b, c and 2 more")
    }

    /// The approved page's block (22 Dec 2026), under Ready.
    @Test func theyShowUnderReady() {
        var summary = BoxStartSummary(agent: "claude", github: true)
        summary.leftOut = [
            BoxLeftOut(name: "gstack, ui-ux-pro-max", why: "too large, they stay on your Mac"),
            BoxLeftOut(name: "huggingface", why: "off · turn it on", command: "rv mcp trust"),
        ]
        func ready(_ columns: Int) -> [String] {
            BoxStartLine.ready(
                summary, wall: .linux, keys: 2, seconds: 1.8, folder: false, next: nil, columns: columns,
                ink: Ink(colorOffPalette)
            ).components(separatedBy: "\r\n")
        }
        let wide = ready(80)
        #expect(wide[0].hasPrefix("✓ Ready     micro-VM · 2 keys · gh"))
        #expect(Array(wide[1...]) == [
            "  Ctrl-] d steps away · rv undo rewinds a turn",
            "",
            "  Not in this box:",
            "  gstack, ui-ux-pro-max   too large, they stay on your Mac",
            "  huggingface             off · turn it on: rv mcp trust",
            "",
        ])
        #expect(Array(ready(50)[3...]) == [
            "  Not in this box:",
            "  gstack, ui-ux-pro-max",
            "    too large, they stay on your Mac",
            "  huggingface",
            "    off · turn it on: rv mcp trust",
            "",
        ])
    }

    /// Said once per set, and only counted as said when it was shown: a
    /// start that failed first says it on the next one.
    @Test func saidOncePerSetAndOnlyWhenShown() throws {
        let config = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-left-out-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: config, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: config) }

        let skills = try #require(BoxSkillsLine.once([kept("gstack")], configDirectory: config))
        #expect(BoxSkillsLine.once([kept("gstack")], configDirectory: config) == skills)
        skills.remember()
        #expect(BoxSkillsLine.once([kept("gstack")], configDirectory: config) == nil)
        #expect(BoxSkillsLine.once([kept("gstack"), kept("big")], configDirectory: config) != nil)

        let off = try #require(BoxMCPPickup.offNote(["huggingface"], configDirectory: config))
        #expect(off.why == "off · turn it on" && off.command == "rv mcp trust")
        off.remember()
        #expect(BoxMCPPickup.offNote(["huggingface"], configDirectory: config) == nil)
        #expect(BoxMCPPickup.offNote(["huggingface", "wax"], configDirectory: config)?.why == "off · turn them on")
    }
}
