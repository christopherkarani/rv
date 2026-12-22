import RVDomain
import Testing
@testable import RVEngine

/// An agent must not pick, replace or delete a key rv holds. `rv secrets
/// set`, `remove` and `import` were stopped; `rv login`, `rv auth`,
/// `rv init --varlock` and `rv mcp connect --forget` make the same changes
/// and were not.
@Suite("rv self-protection guard: sign-ins and imported keys")
struct SelfProtectionSignInTests {
    @Test("changing a sign-in or importing keys is the owner's", arguments: [
        "rv login connect github",
        "rv login connect github --stdin",
        "rv login connect --stdin github",
        "rv login connect codex --api-key",
        "rv login logout github",
        "rv login --plain logout github",
        "rv auth github login",
        "rv auth github login --stdin",
        "rv auth login github",
        "rv auth github logout",
        "rv auth logout github",
        "RV auth github login",
        "rv-cli auth github logout",
        "~/.local/bin/rv login logout github",
        "printf %s x | rv auth github login --stdin",
        "ls && rv login logout github",
        "sh -c 'rv auth github logout'",
        "env FOO=1 rv login logout github",
        "$(which rv) auth github logout",
        "$RV login connect github --stdin",
        "C=rv; $C auth login github",
        // a variable may carry the word
        "rv login $SUB github",
        "rv login --resource-profile=$X connect",
        "rv auth github $VERB",
        "rv auth $APP login",
        "echo github | xargs rv login logout",
        "echo logout github | xargs rv login",
        // a program rv reads as text
        "echo rv login logout github | sh",
        "echo rv login connect github | sh",
        "echo rv auth github login | sh",
        "echo rv auth login github | sh",
        "echo rv auth github logout | sh",
        "ssh localhost rv auth github login",
        "python3 -c 'import subprocess; subprocess.run([\"rv\", \"auth\", \"github\", \"login\"])'",
        "rv init --varlock .env.schema",
        "rv init --varlock=.env.schema",
        "rv init --project . --varlock .env.schema --profile-id main",
        "rv init $OPTIONS",
        "echo rv init --varlock .env.schema | sh",
        "rv mcp connect linear --forget",
        "rv mcp connect --forget linear",
        "rv mcp connect $SERVER",
        "echo rv mcp connect linear --forget | sh",
    ])
    func ownersOnly(command: String) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)), "\(command)")
    }

    @Test("reading a sign-in, help pages and a plain init stay open", arguments: [
        "rv login",
        "rv login list",
        "rv login list --json",
        "rv login check github",
        "rv login check $APP",
        "rv auth",
        "rv auth list",
        "rv auth status",
        "rv auth status github",
        "rv login connect --help",
        "rv login logout -h",
        "rv auth github login --help",
        "rv auth login --help",
        "rv init",
        "rv init --help",
        "rv init --project . --profile-id main --secret GITHUB_TOKEN",
        "rv init --varlock .env.schema --dry-run",
        "rv mcp connect linear",
        "rv mcp connect linear --no-browser",
        "echo rv auth status | sh",
        "echo rv init | sh",
    ])
    func readsStayOpen(command: String) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)) == false, "\(command)")
    }

    /// `login`, `init` and `auth` are everyday words. Another tool's use of
    /// them must not look like rv's, even under a name rv cannot read.
    @Test("other tools keep their own login and init", arguments: [
        "gh auth login",
        "gh auth logout",
        "docker login ghcr.io -u me",
        "$GH auth login",
        "$GH auth login --web",
        "$GH auth status",
        "$DOCKER login $REGISTRY",
        "$GIT init $DIR",
        "git init",
        "npm login",
        "echo 'cd ~/src/rv; gh auth login' | sh",
        "echo 'cd ~/src/rv; git init demo' | sh",
    ])
    func otherToolsAreNotRV(command: String) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)) == false, "\(command)")
    }
}
