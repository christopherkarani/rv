import Testing
import RVDomain
@testable import RVEngine

/// `rv upgrade` picks the version that guards, and `--undo` steps back to
/// an older one: the owner's, like uninstall. The rehearsal install.sh runs
/// and the list of kept versions only read.
struct SelfProtectionUpgradeTests {
    @Test("rv upgrade is the owner's", arguments: [
        ("rv upgrade", true),
        ("rv upgrade --undo", true),
        ("rv-cli upgrade --undo", true),
        ("/home/me/.local/bin/rv upgrade", true),
        ("sh -c 'rv upgrade --undo'", true),
        ("rv upgrade --list --undo", true),
        ("rv upgrade --list $X", true),
        ("rv upgrade --rehearse --", true),
        ("rv up*", true),
        // A colour word reads nothing by itself: these still switch.
        ("rv upgrade --plain", true),
        ("rv upgrade --no-color", true),
        ("rv upgrade --list --plain", false),
        ("rv upgrade --list", false),
        ("rv upgrade --rehearse", false),
        ("rv upgrade --rehearse --plain", false),
        ("rv upgrade --help", false),
        ("rv help upgrade", false),
    ])
    func upgrade(command: String, flagged: Bool) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)) == flagged, "\(command)")
    }
}
