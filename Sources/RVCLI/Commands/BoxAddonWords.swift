import Foundation
import RVIsolation

/// The Swift add-on's row on `rv claude`'s first start in a Swift folder,
/// as the approved mockup draws it (Chris, 2026-12-21, "all five as
/// shown", https://claude.ai/artifact/BSjRgZMkxSWMt8UiswNmsv):
///
///     ⠋ Swift     adding Swift 6.4 for this folder  ━━━━──── 212 / 512 MB   only the first time
///     ⠙ Box       waiting for Swift
///     ✓ Swift     Swift 6.4 · 512 MB                                  5.2s
///     ! Swift     didn't download · the box starts without it   next start tries again
///
/// Later starts show no row; the Ready line says `swift 6.4`. The box's own
/// browser (Chris, 23 Dec 2026) comes the same way, for every folder:
/// `adding a browser for your boxes`, and the Ready line says `browser`. Pure.
enum BoxAddonWords {
    /// `Swift 6.4`.
    static func title(_ addon: BoxAgentImage.Addon) -> String {
        if addon.name == BoxBrowser.addonName { return "Chromium" }
        let minor = addon.version.split(separator: ".").prefix(2).joined(separator: ".")
        return "\(BoxAddons.rowLabel(addon)) \(minor)"
    }

    /// The Box row while the add-on comes: `waiting for Swift`.
    static func boxWaiting(_ addon: BoxAgentImage.Addon) -> InkLiveRow {
        InkLiveRow("waiting for \(BoxAddons.rowLabel(addon))")
    }

    /// The running row.
    static func row(_ addon: BoxAgentImage.Addon, _ progress: BoxImageProgress) -> InkLiveRow {
        let words = addon.marker == nil ? "adding a \(addon.name) for your boxes" : "adding \(title(addon)) for this folder"
        if progress.unpacking {
            return InkLiveRow(
                words, bar: InkLiveRow.Bar(done: 1, total: 1, shimmers: false), right: "unpacking", barAfterText: true)
        }
        if let retry = progress.retry {
            return InkLiveRow(
                words, bar: progress.total > 0 ? InkLiveRow.Bar(done: progress.done, total: progress.total) : nil,
                right: "reconnecting · \(retry.attempt) of \(retry.limit)", rightWarns: true, barAfterText: true)
        }
        guard progress.total > 0 else { return InkLiveRow(words, right: firstTime) }
        return InkLiveRow(
            words, bar: InkLiveRow.Bar(done: progress.done, total: progress.total),
            right: amount(done: progress.done, total: progress.total) + "   " + firstTime, barAfterText: true)
    }

    static let firstTime = "only the first time"

    /// `212 / 512 MB`.
    static func amount(done: Int64, total: Int64) -> String {
        let mb = { (bytes: Int64) in Int((Double(bytes) / 1_000_000).rounded(.down)) }
        return "\(mb(min(done, total))) / \(Int((Double(total) / 1_000_000).rounded())) MB"
    }

    /// The ✓ row's words: `Swift 6.4 · 512 MB`.
    static func done(_ addon: BoxAgentImage.Addon, bytes: Int64) -> String {
        bytes > 0 ? "\(title(addon)) · \(BoxImageWords.size(bytes))" : title(addon)
    }

    /// The ! row: the box starts without it.
    static let failed = "didn't download · the box starts without it"
    static let again = "next start tries again"
}
