#if os(macOS)
import SwiftTUICLI
import Testing
@testable import RVWorkspaceTUI
import RVTheme

@Test func inkUsesRvsTerminalPaletteOnDark() {
    #expect(WorkspaceInk.hex(.rv, background: .dark) == 0xB8A9FF)
    #expect(WorkspaceInk.hex(.watch, background: .dark) == 0xFFCF6B)
    #expect(WorkspaceInk.hex(.stop, background: .dark) == 0xFF7A7A)
    #expect(WorkspaceInk(background: .dark).watch == Color(hexRGB: 0xFFCF6B))
}

#endif
