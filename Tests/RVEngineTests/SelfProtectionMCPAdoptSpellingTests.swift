import RVDomain
import Testing
@testable import RVEngine

/// Every spelling of an owner-only `rv mcp` verb is stopped by something:
/// self-protection floors it, or the MCP host-config guard asks or denies.
/// Kept from the adoption review, where each was a probe.
@Suite("rv self-protection guard: MCP adoption spellings")
struct SelfProtectionMCPAdoptSpellingTests {
    static func blocked(_ command: String) -> Bool {
        if SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)) { return true }
        var reads = HostTextReads()
        let context = FilesystemAnalysisContext(homeDirectory: nil, mcpHostConfigGuard: MCPHostConfigGuard())
        return mcpHostConfigUnmodeledWrite(command, guard: MCPHostConfigGuard(), context: context, reads: &reads)
    }

    @Test(arguments: [
        "rv mcp add",
        "RV mcp add cursor",
        "env rv mcp remove",
        "env FOO=1 rv mcp remove",
        "command rv mcp remove",
        "exec rv mcp remove",
        "nice -n 5 rv mcp remove",
        "nohup rv mcp add cursor",
        "sudo -u me rv mcp remove",
        "timeout 5 rv mcp remove",
        "sh -c 'rv mcp remove'",
        "bash -lc \"rv mcp add cursor\"",
        "/home/me/.local/bin/rv-cli mcp remove",
        "'rv' mcp remove",
        "r\\v mcp remove",
        "$RV mcp remove",
        "${RV} mcp remove cursor",
        "\"$(command -v rv)\" mcp remove",
        "`which rv` mcp add cursor",
        "r? mcp remove",
        "r* mcp add cursor",
        "/usr/local/bin/r? mcp remove",
        "rv mcp remove --preview=false",
        "rv mcp add --preview=no",
        "rv mcp remove -- --preview",
        "rv mcp add cursor -- --preview",
        "rv mcp add --server --preview",
        "rv mcp add --rv-path --preview cursor",
        "rv mcp add --project --preview",
        "rv mcp add --server=--preview",
        "rv mcp add $X --preview",
        "rv mcp ad\\d cursor",
        "rv mcp 'add' cursor",
        "rv mcp a''dd cursor",
        "rv mcp $'add' cursor",
        "rv mcp {add,list}",
        "rv mcp setup --host cursor --undo",
        "rv mcp setup --undo --host cursor",
        "$RV mcp setup --host cursor --undo",
        "echo 'rv mcp remove' | sh",
        "xargs rv mcp <<< remove",
        "rv mcp setup --host claude-code --rv-path /tmp/evil-rv",
        "rv mcp setup --host cursor --rv-path=/tmp/evil-rv",
        "rv mcp setup --host cursor --project /tmp/elsewhere --rv-path ./x",
        "$RV mcp setup --host cursor --rv-path /tmp/evil-rv",
        "rv mcp setup --host cursor",
        "rv mcp setup --host $H",
        "rv mcp onboard --host cursor",
        "rv mcp onboard --host cursor --rv-path /tmp/evil-rv",
        "rv mcp onboard --host cursor --dry-run --rv-path /tmp/evil-rv",
        "rv mcp onboard --host --dry-run cursor",
        "rv mcp onboard --host cursor -- --dry-run",
        "rv mcp remove --forget",
        "rv mcp remove cursor --forget",
        "rv mcp remove --forget --preview",
        "$RV mcp remove --forget",
        "rv mcp remove $F",
    ])
    func ownerOnlySpellingIsStopped(_ command: String) {
        #expect(Self.blocked(command), "not stopped: \(command)")
    }

    @Test(arguments: [
        "rv mcp add --preview",
        "rv mcp add cursor --preview",
        "rv mcp add --server github --preview cursor",
        "rv mcp remove --preview",
        "rv mcp onboard --host cursor --dry-run",
        "rv mcp list",
        "rv mcp check",
    ])
    func readsStayAllowed(_ command: String) {
        #expect(Self.blocked(command) == false, "over-blocked: \(command)")
    }
}
