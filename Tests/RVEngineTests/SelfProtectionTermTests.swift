import Testing
import RVDomain
@testable import RVEngine

/// `rv term` answers proposals from the keyboard at the owner's terminal
/// (J3), so an agent holding a pseudo-terminal gets the "rv protects
/// itself" stop. One frame (`--once`) and the help page stay open.
struct SelfProtectionTermTests {
    @Test("rv term is the owner's", arguments: [
        ("rv term", true),
        ("rv term --view needs-you", true),
        ("rv-cli term", true),
        ("/home/me/.local/bin/rv term", true),
        ("script -q /dev/null rv term", true),
        ("env -i rv term", true),
        ("sh -c 'rv term'", true),
        ("echo rv term | sh", true),
        ("python3 -c 'import os; os.system(\"rv term\")'", true),
        ("rv term --once --", true),
        ("rv term --once $X", true),
        ("rv term --once --view", true),
        ("rv t*", true),
        // A box run's id opens its page; with `--once` still one frame.
        ("rv term cc8a1", true),
        ("rv term cc8a1 box --once", true),
        ("rv term cc8a1 --once --", true),
        ("rv term ../x --once", true),
        ("rv term $ID --once", true),
        ("rv term --once", false),
        ("rv term --once --view stream", false),
        ("rv term --view=needs-you --once", false),
        ("rv term cc8a1 --once", false),
        ("~/.local/bin/rv term A1B2C3D4 --once </dev/null 2>&1 | head -30", false),
        ("rv term box --once --view stream", false),
        ("rv term --help", false),
        ("rv help term", false),
        ("rv status", false),
    ])
    func term(command: String, flagged: Bool) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)) == flagged, "\(command)")
    }
}
