import Foundation
import RVTheme

/// What install.sh painted before it handed the screen to rv (bold pass
/// B13: install.sh only fetches, checks and places the guard; rv paints
/// the rest with the one look). install.sh says it in
/// `RV_INSTALL_PAINTED=<header rows>,<step rows>`: the rows from its
/// header line down to where rv starts, and how many of those are steps
/// that fold into rv's verdict.
struct InstallPainted: Equatable, Sendable {
    var headerRows: Int
    var stepRows: Int
    /// Steps install.sh finished in those rows (an upgrade: the guard, the
    /// rehearsal, the switch). One unless it says ("H,S,N").
    var priorSteps = 1
    /// Answers the rehearsal found changed (`RV_INSTALL_CHANGED`).
    var changed = 0
    /// The header's word and grey note: `install` `0.4.0`.
    var word = "install"
    var note: String?
    var right: String?
    /// When install.sh started, so the verdict's time is the install's.
    var startedAt: Date?
    /// install.sh added the PATH line this run: a new tab sees `rv`.
    var pathAdded = false
    var width = 66

    static func fromEnvironment(_ environment: [String: String], columns: Int) -> InstallPainted? {
        guard let raw = environment["RV_INSTALL_PAINTED"] else { return nil }
        let parts = raw.split(separator: ",").compactMap { Int($0) }
        // `0,0`: install.sh drew the header but printed lines it can't
        // count (a warning), so nothing above rv's lines is rewritten.
        guard parts.count == 2 || parts.count == 3, parts[0] >= 0, parts[0] < 100, parts[1] >= 0, parts[1] <= parts[0]
        else { return nil }
        var painted = InstallPainted(headerRows: parts[0], stepRows: parts[1])
        if parts.count == 3 { painted.priorSteps = max(0, min(parts[2], 9)) }
        painted.changed = environment["RV_INSTALL_CHANGED"].flatMap { Int($0) }.map { max(0, min($0, 1_000_000)) } ?? 0
        painted.note = environment["RV_INSTALL_NEW_VERSION"].flatMap { $0.isEmpty ? nil : String($0.prefix(32)) }
        painted.right = environment["RV_INSTALL_PLATFORM"].flatMap { $0.isEmpty ? nil : String($0.prefix(40)) }
        painted.startedAt = InstallStart.fromEnvironment(environment)
        painted.pathAdded = environment["RV_INSTALL_PATH_ADDED"] == "1"
        painted.width = columns > 0 ? max(40, min(columns - 2, 66)) : 66
        return painted
    }

    /// ` rv   install  0.4.0  ON            macOS 27 · Apple Silicon`: the
    /// same header install.sh drew, with the verdict's pill after the note.
    func header(ink: Ink, pill: Verdict?) -> String {
        var left = ink.badge + "  " + ink.name(word)
        if let note { left += "  " + ink.detail(note) }
        if let pill { left += "  " + ink.pill(pill) }
        guard let right else { return left }
        let gap = max(2, width - Ink.visibleWidth(left) - Ink.visibleWidth(right))
        return left + String(repeating: " ", count: gap) + ink.detail(right)
    }
}
