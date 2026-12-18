import RVPresentation
import RVTheme
import RVDomain

/// Grouped catalog plus the flags the pretty packs frame needs.
public struct PacksGroupedFrame: Equatable, Sendable {
    public var model: PacksGroupedViewModel
    public var verbose: Bool
    public var expand: Bool
    public var maxPatterns: Int
    public var collapsed: Bool

    public init(
        model: PacksGroupedViewModel,
        verbose: Bool = false,
        expand: Bool = false,
        maxPatterns: Int = 10,
        collapsed: Bool = false
    ) {
        self.model = model
        self.verbose = verbose
        self.expand = expand
        self.maxPatterns = maxPatterns
        self.collapsed = collapsed
    }
}

public struct PacksRenderer: FrameRenderer {
    public typealias Model = PacksGroupedFrame

    public init() {}

    public func render(_ frame: PacksGroupedFrame, palette: Palette) -> [String] {
        renderGrouped(
            frame.model,
            palette: palette,
            verbose: frame.verbose,
            expand: frame.expand,
            maxPatterns: frame.maxPatterns,
            collapsed: frame.collapsed
        )
    }

    // Legacy flat (kept for PacksListFormatTests:2).
    public func render(_ model: PacksViewModel, palette: Palette) -> [String] {
        let width = model.rows.map(\.id.rawValue.count).max() ?? 0
        return model.rows.flatMap { row in
            let id = padRight(row.id.rawValue, to: width)
            let flag = row.isEnabled ? "on" : "off"
            let painted = paint(flag, slot: row.isEnabled ? palette.allow : palette.muted, reset: palette.reset)
            return wrapLine("\(id)  \(painted)")
        }
    }

    /// Renders the grouped catalog with rounded tree guides, enabled markers,
    /// optional pattern details, and a legend.
    public func renderGrouped(
        _ model: PacksGroupedViewModel,
        palette: Palette,
        verbose: Bool = false,
        expand: Bool = false,
        maxPatterns: Int = 10,
        collapsed: Bool = false
    ) -> [String] {
        if model.groups.isEmpty {
            return ["No packs match."]
        }
        // Collapsed path kept for legacy filtered --enabled; otherwise tree (default).
        if collapsed {
            var lines: [String] = []
            for group in model.groups {
                let enabled = group.packs.filter(\.isEnabled)
                let disabledCount = group.packs.count - enabled.count
                let heading = groupHeading(group)
                if enabled.isEmpty && group.refused.isEmpty {
                    lines.append(paint("  \(heading): \(disabledCount) off", slot: palette.muted, reset: palette.reset))
                    continue
                }
                lines.append(paint("  \(heading):", slot: palette.silver, reset: palette.reset))
                for row in enabled {
                    lines.append(packLine(row, palette: palette, verbose: verbose))
                    if verbose {
                        lines.append(contentsOf: patternLines(for: row, palette: palette, expand: expand, maxPatterns: maxPatterns))
                    }
                }
                if disabledCount > 0 {
                    lines.append(paint("    ○ \(disabledCount) off", slot: palette.muted, reset: palette.reset))
                }
                for refused in group.refused {
                    lines.append("    " + paint("✕", slot: palette.deny, reset: palette.reset) + " " + refusedText(refused))
                }
            }
            return lines
        }

        var categoryItems: [OutlineItem] = []
        for group in model.groups {
            var packItems: [OutlineItem] = []
            for pack in group.packs {
                let mark = pack.isEnabled ? "●" : "○"
                let emphasis: OutlineEmphasis = pack.isEnabled ? .allow : .muted
                let label: String
                if verbose {
                    let desc = singleLine(pack.description)
                    label = "\(mark) \(pack.id.rawValue) - \(desc) (\(pack.safePatternCount) safe, \(pack.destructivePatternCount) destructive)"
                } else {
                    label = "\(mark) \(pack.id.rawValue) - \(singleLine(pack.description))"
                }
                if verbose && (!pack.safePatterns.isEmpty || !pack.destructivePatterns.isEmpty) {
                    var patternChildren: [OutlineItem] = []
                    let max = max(1, maxPatterns)
                    if !pack.safePatterns.isEmpty {
                        let total = pack.safePatterns.count
                        let title = (total > max && !expand) ? "Safe patterns (\(total) total)" : "Safe patterns"
                        let safeLines = pack.safePatterns.map { "\($0.name): \($0.pattern)" }
                        let truncated = truncatedForTree(safeLines, expand: expand, max: max)
                        let safeChildren = truncated.map { OutlineItem.text($0, emphasis: .plain) }
                        patternChildren.append(.group(label: title, emphasis: .muted, children: safeChildren))
                    }
                    if !pack.destructivePatterns.isEmpty {
                        let total = pack.destructivePatterns.count
                        let title = (total > max && !expand) ? "Destructive patterns (\(total) total)" : "Destructive patterns"
                        let destrLines = pack.destructivePatterns.map { "\($0.name) [\($0.severity.rawValue)]: \($0.pattern)" }
                        let truncated = truncatedForTree(destrLines, expand: expand, max: max)
                        let destrChildren = truncated.map { OutlineItem.text($0, emphasis: .plain) }
                        patternChildren.append(.group(label: title, emphasis: .muted, children: destrChildren))
                    }
                    packItems.append(.group(label: label, emphasis: emphasis, children: patternChildren))
                } else {
                    packItems.append(.text(label, emphasis: emphasis))
                }
            }
            for refused in group.refused {
                packItems.append(.text("✕ " + refusedText(refused), emphasis: .deny))
            }
            categoryItems.append(.group(label: groupHeading(group), emphasis: .heading, children: packItems))
        }

        var lines = renderTree(root: "Available Packs", emphasis: .plain, children: categoryItems, palette: palette)
        lines.append("")
        lines.append(paint("Legend: ● = enabled, ○ = disabled", slot: palette.muted, reset: palette.reset))
        lines.append("")
        lines.append(paint("Protect a tool: rv protect <tool> (turn it off: rv protect <tool> off)", slot: palette.muted, reset: palette.reset))
        return lines
    }

    /// `custom (yours)` for the owner's packs (G5), else the category.
    private func groupHeading(_ group: PackCategoryGroup) -> String {
        group.isYours ? "\(group.category) (yours)" : group.category
    }

    /// `custom.acme - not loaded: rule 2: pattern does not compile`.
    private func refusedText(_ row: RefusedPackRow) -> String {
        "\(row.label) - not loaded: \(row.why)"
    }

    private func packLine(_ row: GroupedPackRow, palette: Palette, verbose: Bool) -> String {
        let mark = row.isEnabled ? "✓" : "○"
        let markSlot = row.isEnabled ? palette.allow : palette.muted
        let paintedMark = paint(mark, slot: markSlot, reset: palette.reset)
        let idPart = row.id.rawValue
        if verbose {
            let desc = singleLine(row.description)
            let counts = "(\(row.safePatternCount) safe, \(row.destructivePatternCount) destructive)"
            // Upstream: "    {} {} - {} ({} safe, {} destructive)"
            return "    \(paintedMark) \(idPart) - \(desc) \(counts)"
        } else {
            return "    \(paintedMark) \(idPart) - \(row.name)"
        }
    }

    private func patternLines(for row: GroupedPackRow, palette: Palette, expand: Bool, maxPatterns: Int) -> [String] {
        var out: [String] = []
        let max = max(1, maxPatterns)
        // Safe
        if !row.safePatterns.isEmpty {
            out.append(paint("      Safe patterns:", slot: palette.muted, reset: palette.reset))
            let safeStrings = row.safePatterns.map { "\($0.name): \($0.pattern)" }
            out.append(contentsOf: truncatedPatternLines(safeStrings, expand: expand, max: max))
        }
        // Destructive
        if !row.destructivePatterns.isEmpty {
            out.append(paint("      Destructive patterns:", slot: palette.muted, reset: palette.reset))
            let destrStrings = row.destructivePatterns.map {
                let sev = $0.severity.rawValue
                return "\($0.name) [\(sev)]: \($0.pattern)"
            }
            out.append(contentsOf: truncatedPatternLines(destrStrings, expand: expand, max: max))
        }
        return out
    }

    private func truncatedPatternLines(_ lines: [String], expand: Bool, max: Int) -> [String] {
        if lines.isEmpty { return [] }
        if expand || lines.count <= max {
            return lines.map { "        - \($0)" }
        }
        let head = (max + 1) / 2
        let tail = max - head
        let hidden = lines.count - head - tail
        var out: [String] = []
        for l in lines.prefix(head) {
            out.append("        - \(l)")
        }
        out.append("        - ... \(hidden) more patterns (--expand to show all)")
        if tail > 0 {
            for l in lines.suffix(tail) {
                out.append("        - \(l)")
            }
        }
        return out
    }

    private func truncatedForTree(_ lines: [String], expand: Bool, max: Int) -> [String] {
        if lines.isEmpty { return [] }
        if expand || lines.count <= max {
            return lines
        }
        let head = (max + 1) / 2
        let tail = max - head
        let hidden = lines.count - head - tail
        var out: [String] = []
        out.append(contentsOf: lines.prefix(head))
        out.append("... \(hidden) more patterns (--expand to show all)")
        out.append(contentsOf: lines.suffix(tail))
        return out
    }

    private func singleLine(_ text: String) -> String {
        let characters = Array(text)
        var unwrapped = String()
        var index = 0
        while index < characters.count {
            if characters[index] == "\\",
               index + 1 < characters.count,
               characters[index + 1].isWhitespace
            {
                index += 1
                continue
            }
            unwrapped.append(characters[index])
            index += 1
        }
        return unwrapped.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// `rv packs test <pack>` (G4, Packs v6b "Write your own. Prove it works."):
///
///     ✓ flushall         stops 1 · allows 2
///     ✕ flushdb          stops 1 · allows 1
///         ✕ stop: redis-cli FLUSHDB ran
///     – stdin-unverified no examples
///
///     ✓ Ready. rv packs enable database.redis
///
/// A rule with no examples cannot be reached from a command; it neither
/// passes nor fails. The next command is the last line.
public struct PackTestRenderer: FrameRenderer {
    public init() {}

    public func render(_ model: PackTestViewModel, palette: Palette) -> [String] {
        let width = (model.rules.map(\.name.count).max() ?? 0) + 3
        var lines: [String] = []
        for rule in model.rules {
            let name = padRight(rule.name, to: width)
            guard rule.hasExamples else {
                lines.append(paint("  – \(name)no examples", slot: palette.muted, reset: palette.reset))
                continue
            }
            let counts = paint("stops \(rule.stops) · allows \(rule.allows)", slot: palette.muted, reset: palette.reset)
            let mark = rule.failures.isEmpty
                ? paint("✓", slot: palette.allow, reset: palette.reset)
                : paint("✕", slot: palette.deny, reset: palette.reset)
            lines.append("  \(mark) \(name)\(counts)")
            for failure in rule.failures {
                lines.append("      " + paint("✕", slot: palette.deny, reset: palette.reset) + " \(failure)")
            }
        }
        lines.append("")
        if model.passed {
            var last = "  " + paint("✓ Ready.", slot: palette.allow, reset: palette.reset)
            if let turnOn = model.turnOn { last += " " + paint(turnOn, slot: palette.mark, reset: palette.reset) }
            lines.append(last)
        } else {
            let count = model.failedCount
            lines.append("  " + paint("✕ \(count) \(count == 1 ? "rule" : "rules") failed.", slot: palette.deny, reset: palette.reset))
        }
        return lines
    }
}
