import Foundation
import RVIsolation
import RVTheme
import Testing
@testable import RVCLI

/// The Swift add-on's rows, as the approved mockup draws them (Chris,
/// 2026-12-21, https://claude.ai/artifact/BSjRgZMkxSWMt8UiswNmsv).
@Suite("box add-on words")
struct BoxAddonWordsTests {
    static let ink = Ink(colorOffPalette)

    static var swift: BoxAgentImage.Addon {
        get throws { try #require(BoxAgentImage.current.addon("swift")) }
    }

    @Test func theDownloadRowSaysWhatHowFarAndOnce() throws {
        let swift = try Self.swift
        var progress = BoxImageProgress()
        progress.take(.downloading(.image, done: 212_000_000, total: 512_000_000), at: 1)
        var row = BoxAddonWords.row(swift, progress)
        #expect(row.text == "adding Swift 6.4 for this folder")
        #expect(row.right == "212 / 512 MB   only the first time")
        #expect(row.barAfterText)
        row.label = "Swift"
        let drawn = row.frame(spinner: "⠋", columns: 120, ink: Self.ink).text
        #expect(drawn.hasPrefix("⠋ Swift     adding Swift 6.4 for this folder  ━"))
        #expect(drawn.hasSuffix("212 / 512 MB   only the first time"))
        #expect(drawn.count <= 119)
        progress.take(.unpacking(.image), at: 6)
        #expect(BoxAddonWords.row(swift, progress).right == "unpacking")
    }

    @Test func theBrowsersRowSpeaksOfEveryBox() throws {
        let browser = try #require(BoxAgentImage.current.addon("browser"))
        #expect(BoxAddonWords.row(browser, BoxImageProgress()).text == "adding a browser for your boxes")
        #expect(BoxAddonWords.done(browser, bytes: 160_000_000) == "Chromium · 160 MB")
    }

    @Test func theBoxRowWaitsForSwift() throws {
        #expect(BoxAddonWords.boxWaiting(try Self.swift).text == "waiting for Swift")
    }

    @Test func doneAndFailedRows() throws {
        let swift = try Self.swift
        #expect(BoxAddonWords.done(swift, bytes: 512_000_000) == "Swift 6.4 · 512 MB")
        let done = InkLanded("Swift", BoxAddonWords.done(swift, bytes: 512_000_000), seconds: 5.2)
        #expect(done.text(columns: 80, ink: Self.ink).hasPrefix("✓ Swift     Swift 6.4 · 512 MB"))
        let failed = InkLanded("Swift", BoxAddonWords.failed, seconds: nil, warned: true, note: BoxAddonWords.again)
        let line = failed.text(columns: 100, ink: Self.ink)
        #expect(line.hasPrefix("! Swift     didn't download · the box starts without it"))
        #expect(line.hasSuffix("next start tries again"))
    }

    @Test func readyNamesTheAddonAndTheBoxRowItsMemory() throws {
        var summary = BoxStartSummary(agent: "claude")
        summary.servers = ["wax"]
        summary.github = true
        summary.addons = [BoxAddons.readyWord(try Self.swift)]
        let ready = BoxStartLine.ready(
            summary, wall: .linux, keys: 0, seconds: 1.9, folder: false, next: nil, columns: 100, ink: Self.ink)
        #expect(ready.contains("micro-VM · swift 6.4 · wax, gh"))
        #expect(BoxStartLine.boxDetail(wall: .linux, cpus: 2, memoryMiB: BoxAddons.memoryMiB(base: nil, addons: [try Self.swift]))
            == "micro-VM · 2 CPUs · 4 GB")
    }
}
