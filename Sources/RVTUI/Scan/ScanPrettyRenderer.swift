import RVDomain
import RVPresentation
import RVTheme

public struct ScanPrettyRenderer: FrameRenderer {
    public init() {}

    public func render(_ model: ScanViewModel, palette: Palette) -> [String] {
        var lines: [String] = []
        if model.rows.isEmpty {
            lines.append(Ink(palette).detail("No deny findings."))
        } else {
            for row in model.rows {
                lines.append(findingLine(row, palette: palette))
                lines.append(whereLine(row, palette: palette))
            }
        }
        for warning in model.warnings {
            lines.append(
                Ink(palette).warn("warning \(warning.code): \(DisplayedText.field(warning.message))")
            )
        }
        lines.append(summaryLine(model, palette: palette))
        if model.setupNudgeRecommended {
            lines.append(
                Ink(palette).detail("Some hosts are not wired. Run rv setup or rv doctor.")
            )
        }
        return lines
    }

    private func findingLine(_ row: ScanFindingRow, palette: Palette) -> String {
        let rule = Ink(palette).bad(row.ruleLabel)
        let command = Ink(palette).name(DisplayedText.field(row.commandDisplay))
        let countSuffix = row.count > 1 ? Ink(palette).detail(" ×\(row.count)") : ""
        return "\(rule)  \(command)\(countSuffix)"
    }

    /// The agent, the file the command was found in, and its session.
    private func whereLine(_ row: ScanFindingRow, palette: Palette) -> String {
        let parts = [row.host.rawValue, DisplayedText.field(row.sourcePath)]
            + (row.sessionID.map { ["session \(DisplayedText.field($0))"] } ?? [])
        return "  " + Ink(palette).detail(parts.joined(separator: " · "))
    }

    /// "1 file scanned, 1 event, 2 findings".
    func summaryLine(_ model: ScanViewModel, palette: Palette) -> String {
        let files = Self.counted(model.filesScanned, "file")
        let events = Self.counted(model.eventsExtracted, "event")
        let findings = Self.counted(model.rows.count, "finding")
        return Ink(palette).detail("\(files) scanned, \(events), \(findings)")
    }

    private static func counted(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }
}
