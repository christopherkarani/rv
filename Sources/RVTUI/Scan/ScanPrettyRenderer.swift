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

    private func summaryLine(_ model: ScanViewModel, palette: Palette) -> String {
        let findingWord = model.rows.count == 1 ? "finding" : "findings"
        let text =
            "\(model.filesScanned) files scanned, \(model.eventsExtracted) events, \(model.rows.count) \(findingWord)"
        return Ink(palette).detail(text)
    }
}
