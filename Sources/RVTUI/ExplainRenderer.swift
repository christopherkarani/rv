import RVDomain
import RVPresentation
import RVTheme

public struct ExplainRenderer: FrameRenderer {
    public init() {}

    public func render(_ model: ExplainViewModel, palette: Palette) -> [String] {
        var children: [OutlineItem] = [decisionItem(model, palette: palette)]
        if let note = model.observeNote {
            children.append(.leaf(label: observeNoteLabel, value: note, emphasis: .plain))
        }
        children += [
            .group(
                label: "Command",
                emphasis: .heading,
                children: [
                    .leaf(label: "Input", value: DisplayedText.field(model.command.rawValue), emphasis: .fact),
                ]
            ),
        ]

        if let semantic = semanticItems(model) {
            children.append(.group(label: "Semantic", emphasis: .heading, children: semantic))
        }

        if let match = matchItems(model) {
            children.append(.group(label: "Match", emphasis: .mark, children: match))
        }

        if model.decisionTone == .incomplete {
            children.append(.leaf(label: "Reason", value: model.fact, emphasis: .plain))
        }

        if let notes = explanationItems(model) {
            children.append(.group(label: "Explanation", emphasis: .plain, children: notes))
        }

        if !model.steps.isEmpty {
            children.append(
                .group(
                    label: "Pipeline",
                    emphasis: .trace,
                    children: model.steps.map { step in
                        .leaf(label: step.label, value: step.displayOutcome, emphasis: .muted)
                    }
                )
            )
        }

        if !model.suggestions.isEmpty {
            children.append(
                .group(label: "Suggestions", emphasis: .mark, children: suggestionItems(model))
            )
        }

        if !model.alsoMatches.isEmpty {
            children.append(
                .group(
                    label: "Also matches",
                    emphasis: .mark,
                    children: model.alsoMatches.map { .leaf(label: $0.label, value: $0.display, emphasis: .plain) }
                )
            )
        }

        if !model.offPacks.isEmpty {
            children.append(
                .group(
                    label: "Packs that are off",
                    emphasis: .mark,
                    children: model.offPacks.map {
                        .group(label: $0.display, emphasis: .plain, children: [.text("$ \($0.turnOn)", emphasis: .fact)])
                    }
                )
            )
        }

        if let next = model.nextAction {
            children.append(.leaf(label: "Next", value: next, emphasis: .plain))
        }

        return renderTree(
            root: model.heading,
            emphasis: .plain,
            children: children,
            palette: palette
        )
    }
}

/// `Decision: BLOCKED` in the verdict's tone; an observe verdict
/// (`Decision: ◐ Would stop`, `Decision: ✕ Stopped, in every mode`)
/// paints only its glyph, in the glyph's ink, and the words bold.
private func decisionItem(_ model: ExplainViewModel, palette: Palette) -> OutlineItem {
    let words = model.explainDecisionWord
    guard model.observeDecisionWords != nil, leadsWithGlyph(words) else {
        return .text("Decision: \(words)", emphasis: outlineEmphasis(model.decisionTone))
    }
    return .painted("Decision: " + paintLeadingGlyph(words, rest: .name, palette: palette))
}

private func semanticItems(_ model: ExplainViewModel) -> [OutlineItem]? {
    guard let semantic = model.semantic else { return nil }
    var items: [OutlineItem] = [
        .leaf(label: "Action", value: semantic.action, emphasis: .fact),
        .leaf(label: "Scope", value: semantic.scope, emphasis: .plain),
    ]
    if let effect = semantic.effect {
        items.append(.leaf(label: "Effect", value: effect, emphasis: .fact))
    }
    if let remote = semantic.remote {
        items.append(.leaf(label: "Remote", value: DisplayedText.field(remote), emphasis: .plain))
    }
    if let ref = semantic.ref {
        items.append(.leaf(label: "Ref", value: DisplayedText.field(ref), emphasis: .plain))
    }
    if let pathspec = semantic.pathspec {
        items.append(.leaf(label: "Pathspec", value: DisplayedText.field(pathspec), emphasis: .plain))
    }
    if let path = semantic.path {
        items.append(.leaf(label: "Path", value: DisplayedText.field(path), emphasis: .plain))
    }
    if let kind = semantic.kind {
        items.append(.leaf(label: "Kind", value: kind, emphasis: .fact))
    }
    if let category = semantic.category {
        items.append(.leaf(label: "Category", value: category, emphasis: .fact))
    }
    if let catalogRule = semantic.catalogRule {
        items.append(.leaf(label: "Catalog", value: catalogRule, emphasis: .plain))
    }
    if let wrappers = semantic.wrappers, wrappers.isEmpty == false {
        items.append(
            .leaf(label: "Wrappers", value: wrappers.joined(separator: " → "), emphasis: .plain)
        )
    }
    return items
}

private func matchItems(_ model: ExplainViewModel) -> [OutlineItem]? {
    if model.decisionTone == .incomplete {
        return nil
    }
    var match: [OutlineItem] = []
    if let rule = model.ruleDisplay {
        match.append(.leaf(label: "Rule", value: DisplayedText.field(rule), emphasis: .fact))
    }
    if let pack = model.packDisplay {
        match.append(.leaf(label: "Pack", value: pack, emphasis: .plain))
    }
    if let pattern = model.patternName {
        match.append(.leaf(label: "Pattern", value: pattern, emphasis: .plain))
    }
    if let regex = model.regex {
        match.append(.regex(label: "Regex", pattern: regex))
    }
    if let severity = model.severityDisplay {
        match.append(.leaf(label: "Severity", value: severity, emphasis: .fact))
    }
    if model.decisionTone == .deny {
        match.append(.leaf(label: "Reason", value: model.fact, emphasis: .plain))
    }
    return match.isEmpty ? nil : match
}

private func explanationItems(_ model: ExplainViewModel) -> [OutlineItem]? {
    guard let explanation = model.explanation else { return nil }
    let notes = explanationLines(from: explanation)
    if notes.isEmpty { return nil }
    return notes.map { note in
        note.isEmpty ? .spacer : .text(note, emphasis: .plain)
    }
}

private func suggestionItems(_ model: ExplainViewModel) -> [OutlineItem] {
    model.suggestions.map { suggestion in
        var children: [OutlineItem] = []
        if let command = suggestion.command {
            children.append(.text("$ \(command)", emphasis: .fact))
        }
        if let url = suggestion.url {
            children.append(.text("See: \(url)", emphasis: .muted))
        }
        let label = "\(suggestion.kind.title): \(suggestion.text)"
        if children.isEmpty {
            return .text(label, emphasis: .plain)
        }
        return .group(label: label, emphasis: .plain, children: children)
    }
}

private func outlineEmphasis(_ tone: DecisionTone) -> OutlineEmphasis {
    switch tone {
    case .allow:
        return .allow
    case .deny:
        return .deny
    case .incomplete:
        return .fact
    }
}

// MARK: - rv why <code>

/// `rv why <code>` and bare `rv why`: the anatomy of a stop in the one look
/// (bolder, 2026-12-20). The header carries the verdict pill and when, who
/// and where; the command and its harm sit on a bar; then Title-case rows;
/// the next command last.
///
///      rv   why   STOPPED            Sat 21 Nov 14:02 · claude · in ~/code/app
///
///       ▌ ✕ git push --force origin main
///       ▌ Rewrites main on the remote.
///
///       Rule    core.git:push-force
///       Safer   git push --force-with-lease
///
///     > Every decision this week: rv log
public struct DecisionStoryRenderer: FrameRenderer {
    static let labelWidth = 8
    /// The widest the header stretches.
    public static let maxWidth = 80

    public init() {}

    public func render(_ story: DecisionStory, palette: Palette) -> [String] {
        render(story, palette: palette, width: 80)
    }

    public func render(_ story: DecisionStory, palette: Palette, width: Int) -> [String] {
        let ink = Ink(palette)
        let stopped = story.outcome == .stopped
        let word = CommandVocabulary.Alias.why.rawValue
        let tone: Tone = stopped ? .bad : .warn
        // A long command wraps on the bar, three lines at most.
        let commandLines = Ink.wrapped(story.command, width: max(width, 40) - 6).enumerated().map { index, text in
            "  " + ink.bar(tone, (index == 0
                ? ink.paint(story.outcome.glyph.rawValue, story.outcome.glyph.tone) + " " : "  ") + ink.name(text))
        }
        var lines = [
            ink.header(word, pill: stopped ? .stopped : .watching, right: story.context,
                       width: min(max(width, 40), Self.maxWidth)),
            "",
        ] + commandLines + [
            "  " + ink.bar(tone, story.why),
            "",
            row("Rule", ink.detail(story.rule), ink: ink),
        ]
        switch story.outcome {
        case .stopped:
            if story.holdsInEveryMode {
                lines.append(row("Holds", "in every mode, watching too", ink: ink))
            }
        case .wouldStop:
            lines.append(row("Ran", "watch mode let it run; guarding would stop it", ink: ink))
        case .wouldAsk:
            lines.append(row("Ran", "watch mode let it run; guarding would ask you first", ink: ink))
        }
        if let safer = story.safer {
            lines.append(row("Safer", ink.command(safer), ink: ink))
        }
        if let who = story.who {
            lines.append(row("Who", who, ink: ink))
        }
        if story.commandMissing {
            lines.append(row("Note", ink.detail("rvd kept no command text for this one"), ink: ink))
        }
        if story.othersSharingCode > 0 {
            let others = story.othersSharingCode == 1 ? "1 other call shares" : "\(story.othersSharingCode) other calls share"
            lines.append(row("Also", ink.detail("\(others) this code; this is the newest"), ink: ink))
        }
        let next = story.othersSharingCode > 0
            ? (DecisionStory.nextCommand + " --all", "find the others with this code")
            : (DecisionStory.nextCommand, "every decision this week")
        lines += [
            "",
            ink.hint(HelpRenderer.nextWords(next.1), command: next.0),
        ]
        return lines
    }

    /// `rv why <code>` for a code no row has.
    public func renderNotFound(code: String, palette: Palette) -> [String] {
        let ink = Ink(palette)
        return [
            "\(ink.stopped) \(ink.name("No decision \(DisplayedText.field(code)) in rv's log this week."))",
            "",
            ink.hint("Find its code:", command: DecisionStory.nextCommand),
        ]
    }

    private func row(_ label: String, _ body: String, ink: Ink) -> String {
        "  " + ink.detail(padRight(label, to: Self.labelWidth)) + body
    }
}
