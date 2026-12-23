import RVDomain
import Testing
@testable import RVEngine

@Suite("a shell left waiting for commands")
struct WaitingShellTests {
    @Test("a shell with nothing to run is opened to type into", arguments: [
        "bash", "bash -i", "bash -l", "zsh -f", "/bin/sh", "bash --norc --noprofile", "bash --rcfile /dev/null",
        "bash -o pipefail", "bash -s", "bash -", "$SHELL -l", "\"$SHELL\"", "exec bash", "env -i bash", "nohup zsh",
        "sudo bash", "cd src && bash", "ls | head; bash", "bash; ls", "bash 2>&1", "X=1 bash", "if true; then bash; fi",
        "(cd src && zsh)", "bash -c bash", "bash -c 'cd src && exec zsh'", "eval 'bash -l'",
        "sudo -i", "sudo -s", "sudo -u deploy -i", "sudo --login", "doas -s", "su", "su -", "su - deploy", "sudo su -",
        "ssh host", "ssh -p 2222 deploy@host", "ssh -p2222 host", "ssh -tt -i ~/.ssh/id host", "ssh -L 8080:localhost:80 host",
        "ssh -- host", "ssh -t host bash", "ssh host 'bash -l'", "ssh host 'cd app && exec zsh'",
        "script", "script -q /dev/null", "script -q /dev/null bash", "script -qc bash /dev/null", "script out.txt",
        "rlwrap bash", "unbuffer bash -l", "busybox sh", "chroot / bash", "chroot /", "unshare -r bash", "unshare -r",
        "fakeroot bash", "runuser -u deploy bash", "rlwrap -a bash", "newgrp docker",
        "source /dev/stdin", ". /dev/tty", "bash < /dev/tty", "bash /dev/tty", "bash <(cat)", "bash <(cat -)",
    ])
    func isOpened(command: String) {
        #expect(WaitingShell.isOpened(by: ShellCommand(rawValue: command)), "\(command)")
    }

    @Test("a shell the line gives its commands waits for nobody", arguments: [
        "bash x.sh", "bash -x x.sh a b", "bash -c 'ls'", "bash -lc 'ls -la'", "zsh -ic 'ls'", "sh -c 'ls | bash x.sh'",
        "bash --version", "bash --help", "echo ls | bash", "cat x.sh | sh -s -- a", "bash < x.sh", "bash <<< ls",
        "bash <<'E'\nls\nE", "bash -s <<'E'\nls\nE", "echo bash", "which bash", "command -v zsh", "brew install bash",
        "git commit -m bash", "bash scripts/*.sh", "find . -name x.sh -exec bash {} \\;", "ls | xargs bash x.sh",
        "sudo ls", "sudo -i ls", "sudo -l", "sudo -k", "sudo -u deploy ls", "su - deploy -c 'ls'", "su -c ls",
        "ssh host ls", "ssh host 'cd x && ls'", "ssh -N -L 8080:localhost:80 host", "ssh -fN host", "ssh -V",
        "ssh -G host", "ssh -O exit host", "ssh -W a:22 host", "ssh -T git@github.com", "ssh git@github.com",
        "ssh -T work-github", "ssh host < x.sh", "echo ls | ssh host", "ssh", "python3", "python3 -i", "node", "tmux",
        "ssh host bash x.sh", "ssh host 'bash -c ls'", "ssh host 'bash -s' < x.sh", "script -qc 'npm test' /dev/null",
        "script -q /dev/null npm test", "script -q out.txt bash x.sh", "rlwrap ./repl", "unbuffer npm test",
        "unbuffer bash x.sh", "busybox ls", "busybox sh -c ls", "chroot / ls", "unshare -r ls", "fakeroot make",
        "source .venv/bin/activate", ". ./env.sh", "source <(kubectl completion bash)", "bash <(curl -s https://a.b/x.sh)",
        "bash <(cat x.sh)", "chroot", "npm run script", "caffeinate -i make", "bash < /dev/null",
        "echo 'run bash'", "cat <<'E'\nbash\nE",
    ])
    func isFed(command: String) {
        #expect(WaitingShell.isOpened(by: ShellCommand(rawValue: command)) == false, "\(command)")
    }

    @Test("a line too long to read may open one")
    func tooLong() {
        #expect(WaitingShell.isOpened(by: ShellCommand(rawValue: String(repeating: ":;", count: 5000))))
    }
}
