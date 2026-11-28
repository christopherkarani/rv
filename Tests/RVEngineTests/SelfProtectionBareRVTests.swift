import Testing
import RVDomain
@testable import RVEngine

/// Bare `rv` on a terminal with no agent marker opens rv term (Q3), which
/// answers proposals. An agent's own `rv` keeps its markers and gets the
/// four lines, so it stays open; wrapped in a pseudo-terminal or with its
/// environment scrubbed, it is stopped.
struct SelfProtectionBareRVTests {
    @Test("bare rv under a pseudo-terminal or a scrubbed environment is stopped", arguments: [
        "script -q /dev/null rv",
        "script -qc rv /dev/null",
        "script -q /dev/null /usr/local/bin/rv",
        "script -q /dev/null env -i rv",
        "unbuffer rv",
        "unbuffer -p rv",
        "expect -c 'spawn rv; interact'",
        "tmux new-session rv",
        "env -i rv",
        "env - rv",
        "env -i PATH=/usr/bin rv",
        "env -u CLAUDECODE rv",
        "env -uCLAUDECODE rv",
        "env --unset=CLAUDECODE rv",
        "env --ignore-environment rv",
        "/usr/bin/env -i /usr/local/bin/rv",
        "nohup env -i rv",
        "env -i rv-cli",
        "sh -c 'env -i rv'",
        "env -i sh -c rv",
        "bash -c 'script -q /dev/null rv'",
        "echo 'env -i rv' | sh",
        "python3 -c 'import pty; pty.spawn(\"rv\")'",
    ])
    func stopped(command: String) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)), "\(command)")
    }

    @Test("plain rv, help and real commands stay open", arguments: [
        "rv",
        "rv --help",
        "rv -h",
        "rv status",
        "rv log",
        "env rv",
        "env FOO=1 rv",
        "nohup rv",
        "CLAUDECODE= rv",
        "rv | cat",
        "echo rv | cat",
        "env -i rv --help",
        "env -i rv status",
        "unbuffer rv log",
        "script -q /dev/null rv log",
        "script -q /dev/null rv --help",
        "sh -c 'rv'",
    ])
    func open(command: String) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)) == false, "\(command)")
    }
}
