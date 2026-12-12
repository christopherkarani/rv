import RVTheme
import Testing

struct InkTests {
    let plain = Ink(colorOffPalette)
    let color = Ink(Palette(for: ColorCapability(colorsEnabled: true)))

    @Test func timingsReadLikeVercels() {
        #expect(Ink.timing(0) == "[0ms]")
        #expect(Ink.timing(0.024) == "[24ms]")
        #expect(Ink.timing(0.6) == "[0.6s]")
        #expect(Ink.timing(9.94) == "[9.9s]")
        #expect(Ink.timing(14.2) == "[14s]")
        #expect(Ink.timing(125) == "[2m 05s]")
    }

    @Test func colourOffIsTheSameWordsWithNoEscapes() {
        #expect(plain.doneLine("Kept OPENAI_API_KEY", seconds: 0.6) == "✓ Kept OPENAI_API_KEY [0.6s]")
        #expect(plain.hint("Replace it:", command: "rv keys add STRIPE_KEY") == "> Replace it: rv keys add STRIPE_KEY")
        #expect(plain.error("No command \"lnk\".", label: "Every command:", commands: ["rv help all"])
            == "✕ No command \"lnk\".\n\n  Every command:\n    rv help all\n")
        #expect(plain.rv("undo") == "◆ rv undo")
    }

    @Test func eachInkHasItsOwnColour() {
        #expect(color.command("rv keys") == "\u{1B}[38;5;75mrv keys\u{1B}[0m")
        #expect(color.detail("[0.6s]").hasPrefix("\u{1B}[38;5;244m"))
        #expect(color.done.contains("\u{1B}[1;32m"))
        #expect(color.stopped.contains("\u{1B}[1;31m"))
        #expect(color.watched.contains("\u{1B}[1;33m"))
        let light = Ink(Palette(for: ColorCapability(colorsEnabled: true), background: .light))
        #expect(light.command("rv") == "\u{1B}[38;5;25mrv\u{1B}[0m")
    }
}
