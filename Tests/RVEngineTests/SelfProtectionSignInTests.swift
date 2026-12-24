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
        // `login` away from `rv auth` in a program a shell reads
        "echo 'rv auth github 2>/dev/null login --stdin < tok' | sh",
        "echo 'rv </tmp/tok auth github login --stdin' | sh",
        "printf 'rv auth github %s --stdin < tok' login | sh",
        "echo 'rv auth github \"$V\" --stdin < tok' | V=login sh",
        "printf 'rv %s --stdin < tok' 'auth github login' | sh",
        "printf 'rv auth github %s' logout | sh",
        "echo 'rv auth github 2>gh login --stdin < tok' | sh",
        "echo 'gh auth login; rv auth github login' | sh",
        "echo '/tmp/rv auth github logout' | sh",
        "echo '/tmp/rv login logout github' | sh",
        "ssh localhost 'cd ~/src/rv && rv auth github logout'",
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
        "rv login connect github --help",
        "rv login logout github --help",
        "rv secrets import --varlock .env.schema --dry-run # what would it add",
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
        "echo 'cd ~/src/rv; gh auth logout' | sh",
        "ssh localhost 'cd ~/rv && grep -rn logout Sources'",
        "ssh localhost 'cd ~/src/rv && git checkout fix/logout'",
        "ssh localhost 'cd ~/src/rv && grep -rn login Sources/auth'",
        "ssh localhost 'rv auth status; docker login ghcr.io'",
        "ssh localhost 'gh auth login && rv status'",
    ])
    func otherToolsAreNotRV(command: String) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)) == false, "\(command)")
    }

    /// A reading or proposing flag counts only where rv reads it: not in a
    /// comment, and not after `--`.
    @Test("a flag the command never sees does not make it a read", arguments: [
        "rv init --varlock .env.schema # --dry-run",
        "rv init --varlock .env.schema #--dry-run --dry-run",
        "rv init --varlock .env.schema -- --dry-run",
        "rv secrets import --varlock .env.schema # --dry-run",
        "rv secrets import --varlock .env.schema -- --dry-run",
        "rv mcp add linear # --preview",
        "rv mcp remove linear # --preview",
        "rv mcp onboard # --dry-run",
        "rv packs disable core.git # --propose",
        "rv protect npm off # --propose",
        "rv safety relaxed # --propose",
        "rv allowlist add core.git:x --reason y # --propose",
        "sh -c 'rv packs disable core.git # --propose'",
    ])
    func commentsHideNothing(command: String) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)), "\(command)")
    }

    /// `rv run` starts its command on this machine, outside any box, as
    /// `env` does: what it starts is judged as if it stood alone.
    @Test("rv run does not carry a stopped command", arguments: [
        "rv run --secret GITHUB_TOKEN -- rv auth github logout",
        "rv run --secret=GITHUB_TOKEN -- rv auth github login --stdin",
        "rv run --all -- rv uninstall",
        "rv run --all rv uninstall",
        "rv run rv uninstall",
        "rv run -- rv secrets set GITHUB_TOKEN",
        "rv run --secret A --secret B -- rv init --varlock .env.schema",
        "rv run --all -- rv mcp connect linear --forget",
        "rv run --all -- env X=1 rv packs disable core.git",
        "rv run --all -- sh -c 'rv uninstall'",
        "rv run --all -- find . -exec rv uninstall ;",
        "rv run --all -- rv run --all -- rv uninstall",
        "rv run --secret $NAME -- rv uninstall",
        "rv run $OPTIONS rv uninstall",
        "rv --plain run --all -- sh -c 'rv uninstall'",
        "rv >log run --all -- rv uninstall",
        "~/.local/bin/rv run --all -- ~/.local/bin/rv uninstall",
        "rv-cli run --all -- rv-cli uninstall",
        "echo x | xargs rv run --all -- rv uninstall",
        "echo uninstall | xargs rv run --all -- rv",
        "find . -exec rv run --all -- rv uninstall ;",
        "echo rv uninstall | rv run --all -- sh",
    ])
    func rvRunCarriesNothing(command: String) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)), "\(command)")
    }

    @Test("rv run with an ordinary command stays open", arguments: [
        "rv run --secret GITHUB_TOKEN -- gh api user",
        "rv run --secret \"$NAME\" -- npm test",
        "rv run --all -- npm test",
        "rv run --all -- rv auth status",
        "rv run --all -- docker login ghcr.io",
        "rv run --help",
        "rv run",
        "rv run --all",
    ])
    func rvRunStaysOpen(command: String) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)) == false, "\(command)")
    }

    /// A quoted variable is exactly one word, so as an option's value it
    /// cannot bring a flag; unquoted, the shell may split it into several.
    @Test("a quoted value of an option stays open", arguments: [
        "rv init --project \"$PWD\"",
        "rv init --project \"${PWD}\" --profile-id main",
        "rv init --project=\"$PWD\"",
        "rv init --project \"$HOME/work/app\"",
        "rv init --project \"$(pwd)\"",
        "rv init --project \"$(git rev-parse --show-toplevel)\"",
        "cd app && rv init --project \"$PWD\" --secret GITHUB_TOKEN",
        "rv mcp connect \"$SERVER\"",
        "rv mcp connect \"$SERVER\" --no-browser",
        "rv mcp connect linear --scope \"$SCOPE\"",
    ])
    func quotedValuesStayOpen(command: String) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)) == false, "\(command)")
    }

    @Test("a word that may become the flag stays the owner's", arguments: [
        "rv init --project $PWD",
        "rv init --project=$PWD",
        "rv init --project \"\"$PWD",
        "rv init --project \"$@\"",
        "rv init --project \"${X[@]}\"",
        "rv init --project \"$X[@]\"",
        "rv init --project \"${X:-a}\" $Y",
        "rv init \"$X\"",
        "rv init --dry-run-not \"$X\"",
        "rv init --project \"$PWD\" --varlock .env.schema",
        "rv init --project \"$(rv uninstall)\"",
        "rv init --project \"$PWD\" $X",
        "sh -c \"rv init --project \"$X\"\"",
        "sh -c 'rv init --project $X'",
        "rv mcp connect \"$A\" \"$B\"",
        "rv mcp connect \"$A\" linear",
        "rv mcp connect \"$SERVER\" --forget",
        "rv auth github \"$VERB\"",
        "RUN=\"$X\"; rv init $RUN",
    ])
    func splittableWordsStayStopped(command: String) {
        #expect(SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: command)), "\(command)")
    }
}
