import Testing
import RVDomain
import RVPresentation
import RVTheme
@testable import RVTUI

private func hostlessFrame() -> SetupCeremonyFrame {
    SetupCeremonyFrame(
        activity: setupCeremonySearchActivity,
        slots: HookHost.setupSlotOrder.map { SetupSlotView(host: $0, kind: .skipped) },
        closerLines: [setupCeremonyHostlessTitle, setupCeremonyHostlessNext]
    )
}

private func grokWiredFrame() -> SetupCeremonyFrame {
    SetupCeremonyFrame(
        title: setupCeremonyWiringTitle,
        slots: [
            SetupSlotView(host: .grok, kind: .wired, clause: setupGrokReloadClause),
            SetupSlotView(host: .pi, kind: .skipped),
            SetupSlotView(host: .opencode, kind: .skipped),
            SetupSlotView(host: .claude, kind: .skipped),
        ],
        closerLines: [setupCeremonyHooksWired]
    )
}

@Test func setupRenderer_hostless_colorOff_matchesCloser() {
    let lines = SetupRenderer().render(hostlessFrame(), palette: colorOffPalette)
    #expect(lines.contains(SetupRenderer.leadingPad + "◦  Grok"))
    #expect(lines.contains(SetupRenderer.leadingPad + "◦  Pi"))
    #expect(lines.contains(SetupRenderer.leadingPad + "◦  OpenCode"))
    #expect(lines.contains(SetupRenderer.leadingPad + "◦  Claude"))
    #expect(lines.contains(SetupRenderer.leadingPad + "◦  Cursor"))
    #expect(lines.contains(SetupRenderer.leadingPad + setupCeremonySearchActivity))
    #expect(lines.contains(SetupRenderer.leadingPad + setupCeremonyHostlessTitle))
    #expect(lines.contains(SetupRenderer.leadingPad + setupCeremonyHostlessNext))
    #expect(lines.allSatisfy { $0.contains("\u{001B}") == false })
}

@Test func setupRenderer_wiredGrok_squareAndHooksWired() {
    let lines = SetupRenderer().render(grokWiredFrame(), palette: colorOffPalette)
    #expect(lines.contains(SetupRenderer.leadingPad + "•  Grok  reload /hooks"))
    #expect(lines.contains(SetupRenderer.leadingPad + "◦  Pi"))
    #expect(lines.contains(SetupRenderer.leadingPad + "◦  Claude"))
    #expect(lines.contains(SetupRenderer.leadingPad + setupCeremonyWiringTitle))
    #expect(lines.contains(SetupRenderer.leadingPad + setupCeremonyHooksWired))
}

@Test func setupRenderer_markOnlyColor_textUnpainted() {
    let palette = Palette(for: ColorCapability(colorsEnabled: true))
    let lines = SetupRenderer().render(grokWiredFrame(), palette: palette)
    let grok = lines.first { $0.contains("Grok") }!
    let pi = lines.first { $0.contains("Pi") }!
    #expect(grok.hasPrefix(SetupRenderer.leadingPad + palette.heading + "•" + palette.reset + "  Grok"))
    #expect(pi.hasPrefix(SetupRenderer.leadingPad + palette.silver + "◦" + palette.reset + "  Pi"))
    #expect(grok.contains(palette.heading + "Grok") == false)
}

@Test func setupRenderer_progressBar_thinRulesAndPad() {
    let lines = SetupRenderer().render(
        SetupCeremonyFrame(title: setupCeremonyDownloadTitle, progress: 0.5),
        palette: colorOffPalette
    )
    #expect(lines.contains(SetupRenderer.leadingPad + setupCeremonyDownloadTitle))
    let bar = lines.first { $0.contains("━") }!
    #expect(bar.hasPrefix(SetupRenderer.leadingPad))
    let body = String(bar.dropFirst(SetupRenderer.leadingPad.count))
    #expect(body.count == SetupRenderer.progressWidth)
    #expect(body.filter { $0 == "━" }.count == 12)
    #expect(body.filter { $0 == "─" }.count == 12)
    #expect(body.contains("█") == false)
}

@Test func setupRenderer_clampsProgressAndPaintsStatusSpinner() {
    let palette = Palette(for: ColorCapability(colorsEnabled: true))
    let over = SetupRenderer().render(
        SetupCeremonyFrame(title: "", progress: 1.5, statusLine: setupCeremonyDownloadComplete),
        palette: palette
    )
    let full = over.first { $0.contains("━") }!
    #expect(String(full.dropFirst(SetupRenderer.leadingPad.count)).filter { $0 == "━" }.count == SetupRenderer.progressWidth)
    #expect(over.contains { $0.contains(palette.allow) && $0.contains("✓") })

    let under = SetupRenderer().render(
        SetupCeremonyFrame(progress: -1, spinnerIndex: 8, activity: setupCeremonySearchActivity),
        palette: colorOffPalette
    )
    let empty = under.first { $0.contains("─") }!
    #expect(String(empty.dropFirst(SetupRenderer.leadingPad.count)).filter { $0 == "─" }.count == SetupRenderer.progressWidth)
    #expect(under.contains { $0.contains("⠹") && $0.contains(setupCeremonySearchActivity) })

    let bare = SetupRenderer().render(
        SetupCeremonyFrame(
            statusLine: "",
            slots: [SetupSlotView(host: .grok, kind: .skipped, clause: "")],
            closerLines: []
        ),
        palette: colorOffPalette
    )
    #expect(bare.contains(SetupRenderer.leadingPad + "◦  Grok"))

    let check = SetupRenderer().render(
        SetupCeremonyFrame(statusLine: setupCeremonyDownloadComplete),
        palette: colorOffPalette
    )
    #expect(check.contains(SetupRenderer.leadingPad + setupCeremonyDownloadComplete))
}

@Test func setupRenderer_plainStatusAndSpinnerWithoutActivity() {
    let plain = SetupRenderer().render(
        SetupCeremonyFrame(statusLine: "Downloading"),
        palette: colorOffPalette
    )
    #expect(plain.contains(SetupRenderer.leadingPad + "Downloading"))
    #expect(plain.contains { $0.contains("✓") } == false)

    let spinning = SetupRenderer().render(
        SetupCeremonyFrame(spinnerIndex: 0),
        palette: colorOffPalette
    )
    #expect(spinning.contains { $0.contains("⠋") })
    #expect(spinning.contains { $0.contains(setupCeremonySearchActivity) } == false)
}
