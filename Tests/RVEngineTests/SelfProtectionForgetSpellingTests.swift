import RVDomain
import Testing
@testable import RVEngine

@Suite("rv self-protection guard: remove --forget spellings")
struct SelfProtectionForgetSpellingTests {
    @Test(arguments: [
        "rv mcp remove --forget", "rv mcp remove --preview --forget", "rv mcp remove --forget --preview",
        "rv mcp remove cursor --forg''et --preview", "rv mcp remove --preview \"--forget\"", "rv mcp remove --preview '--forget'",
        "rv mcp remove --preview --forg\\et", "rv mcp remove --preview $F", "rv mcp remove --preview --FORGET",
        "$RV mcp remove --forget --preview", "r? mcp remove --preview --forget", "env rv mcp remove --preview --forget",
        "sh -c 'rv mcp remove --forget --preview'", "rv-cli mcp remove --preview --forget",
        "rv mcp remove --preview --forget=true",
    ])
    func forgetStopped(_ command: String) {
        let w = SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command))
        var reads = HostTextReads()
        let context = FilesystemAnalysisContext(homeDirectory: nil, mcpHostConfigGuard: MCPHostConfigGuard())
        let h = mcpHostConfigUnmodeledWrite(command, guard: MCPHostConfigGuard(), context: context, reads: &reads)
        #expect(w || h, "NOT STOPPED: \(command)")
    }

    @Test func plainPreviewStillAllowed() {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: "rv mcp remove --preview")) == false)
    }
}
