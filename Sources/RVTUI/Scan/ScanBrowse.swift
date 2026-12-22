import RVDomain
import RVPresentation
import RVTheme

public struct ScanBrowseState: Equatable, Sendable {
    public var model: ScanViewModel
    public var selectedIndex: Int

    public init(model: ScanViewModel, selectedIndex: Int = 0) {
        self.model = model
        self.selectedIndex = Self.clampedSelection(selectedIndex, rowCount: model.rows.count)
    }

    /// Returns the next browse state after applying `event`.
    public func applying(_ event: ScanBrowseEvent) -> ScanBrowseState {
        var next = self
        switch event {
        case .up:
            guard next.model.rows.isEmpty == false else { break }
            next.selectedIndex = max(0, next.selectedIndex - 1)
        case .down:
            guard next.model.rows.isEmpty == false else { break }
            next.selectedIndex = min(next.model.rows.count - 1, next.selectedIndex + 1)
        case .enter, .quit, .noop:
            break
        }
        next.selectedIndex = Self.clampedSelection(next.selectedIndex, rowCount: next.model.rows.count)
        return next
    }

    fileprivate static func clampedSelection(_ selectedIndex: Int, rowCount: Int) -> Int {
        guard rowCount > 0 else { return 0 }
        return min(max(0, selectedIndex), rowCount - 1)
    }
}

public enum ScanBrowseEvent: Equatable, Sendable {
    case up
    case down
    case enter
    case quit
    case noop
}

public func scanBrowseState(
    model: ScanViewModel,
    selectedIndex: Int = 0
) -> ScanBrowseState {
    ScanBrowseState(model: model, selectedIndex: selectedIndex)
}

public func scanBrowseReduce(_ state: ScanBrowseState, _ event: ScanBrowseEvent) -> ScanBrowseState {
    state.applying(event)
}

/// Paints the scan browse frame. Never opens a TTY.
public struct ScanBrowseRenderer: FrameRenderer {
    public init() {}

    public func render(_ state: ScanBrowseState, palette: Palette) -> [String] {
        let selectedIndex = ScanBrowseState.clampedSelection(state.selectedIndex, rowCount: state.model.rows.count)
        var lines: [String] = [Ink(palette).detail("RV SCAN"), ""]
        if state.model.rows.isEmpty {
            lines.append(Ink(palette).detail("No deny findings."))
        } else {
            for (index, row) in state.model.rows.enumerated() {
                lines.append(browseListLine(row, selected: index == selectedIndex, palette: palette))
            }
            lines.append("")
            lines.append(contentsOf: browseDetail(state.model.rows[selectedIndex], palette: palette))
        }
        for warning in state.model.warnings {
            lines.append(
                Ink(palette).warn("warning \(warning.code): \(DisplayedText.field(warning.message))")
            )
        }
        lines.append("")
        lines.append(summaryBrowseLine(state.model, palette: palette))
        if state.model.setupNudgeRecommended {
            lines.append(
                Ink(palette).detail("Some hosts are not wired. Run rv setup or rv doctor.")
            )
        }
        lines.append("")
        lines.append(Ink(palette).detail("j/k move · q quit"))
        return lines
    }
}

public func scanBrowseRender(_ state: ScanBrowseState, palette: Palette) -> [String] {
    ScanBrowseRenderer().render(state, palette: palette)
}

private func browseListLine(_ row: ScanFindingRow, selected: Bool, palette: Palette) -> String {
    let marker = selected ? Ink(palette).warn("›") : " "
    let rule = Ink(palette).paint(row.ruleLabel, selected ? .bad : .name)
    let command = Ink(palette).name(DisplayedText.field(row.commandDisplay))
    let countSuffix = row.count > 1 ? Ink(palette).detail(" ×\(row.count)") : ""
    return "\(marker) \(rule)  \(command)\(countSuffix)"
}

private func browseDetail(_ row: ScanFindingRow, palette: Palette) -> [String] {
    var children: [OutlineItem] = [
        .leaf(label: "Host", value: row.host.rawValue, emphasis: .fact),
        .leaf(label: "Pack", value: row.packID.rawValue, emphasis: .plain),
        .leaf(label: "Rule", value: row.ruleLabel, emphasis: .deny),
        .leaf(label: "Command", value: DisplayedText.field(row.commandDisplay), emphasis: .fact),
        .leaf(label: "Path", value: DisplayedText.field(row.sourcePath), emphasis: .muted),
    ]
    if let sessionID = row.sessionID {
        children.append(.leaf(label: "Session", value: DisplayedText.field(sessionID), emphasis: .plain))
    }
    if row.count > 1 {
        children.append(.leaf(label: "Count", value: String(row.count), emphasis: .plain))
    }
    return renderTree(root: "Finding", emphasis: .heading, children: children, palette: palette)
}

private func summaryBrowseLine(_ model: ScanViewModel, palette: Palette) -> String {
    let findingWord = model.rows.count == 1 ? "finding" : "findings"
    let text =
        "\(model.filesScanned) files scanned, \(model.eventsExtracted) events, \(model.rows.count) \(findingWord)"
    return Ink(palette).detail(text)
}
