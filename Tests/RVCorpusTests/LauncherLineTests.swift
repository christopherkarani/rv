import RVDomain
import RVEngine
import Testing

/// What stops typed alone stops behind every launcher, and behind one that
/// only starts its command nothing else does.
@Suite("Lines behind a launcher")
struct LauncherLineTests {
    static let onlyStart = [
        "setsid ", "setsid -f ", "nohup ", "nice -n 10 ", "timeout 60 ", "timeout -k 5 60 ", "time ", "stdbuf -oL ",
        "ionice -c 3 ", "chrt -b 0 ", "taskset -c 0-3 ", "caffeinate -i ", "prlimit --nofile=1024 ",
        "arch -arm64 ", "torsocks ", "timeout 60 setsid ", "rv run -- timeout 60 ",
    ]

    static let others = [
        "flock -n /tmp/l ", "unbuffer ", "gtimeout 60 ", "gnice -n 10 ", "CI=1 uv run ", "CI=1 nohup ", "busybox ", "watch -n 5 ", "script -q /dev/null ", "xcrun ", "uv run ", "uv run -- ",
        "uv run --directory api ", "poetry run ", "pipenv run ", "bundle exec ", "direnv exec . ", "dotenv -- ", "dotenv -f a.env run -- ", "op run -- ",
        "doppler run -- ", "conda run -n x ", "strace -f ", "ltrace ", "valgrind ", "entr ", "rlwrap ", "chroot / ",
        "unshare -n ", "nsenter -t 1 ", "systemd-run --user ", "sandbox-exec -f p.sb ", "tsp ", "nix develop -c ",
        "faketime '1 day ago' ", "xvfb-run -a ", "sudo setsid ", "setsid sudo ",
    ]

    static let stopped = [
        "git push origin +main", "git push origin --delete main", "git push --force", "git reset --hard", "rm -rf ~",
        "sh -c 'git push origin +main'",
    ]

    /// Each stopped behind a launcher when rv only saw that it was not first.
    static let everyday = [
        "git commit -m 'undo git reset --hard'", "echo 'git push --force'", "rg -n 'rm -rf' Sources", "npm test",
        "git status && npm test", "python3 -c \"print('git reset --hard')\"",
    ]

    @Test(arguments: onlyStart + others)
    func whatStopsAloneStops(launcher: String) throws {
        let harness = try StressHarness.dayOne()
        for command in Self.stopped {
            let result = try SubstitutionBodyTests.door(harness, launcher + command)
            #expect(result.decision != .allow, "\((launcher + command).debugDescription)")
        }
    }

    /// The command is not the launcher's last word, or not its only one.
    @Test(
        arguments: [
            "hyperfine 'CMD' ls", "hyperfine ls 'CMD'", "hyperfine --prepare='CMD' ls", "nix-shell --run 'CMD' -p git",
            "script -qc 'CMD' /dev/null", "doppler run --command='CMD'", "watch 'ls; CMD'", "watch -x sh -c 'CMD'",
            "fd | entr -rs 'CMD'", "flock /tmp/l -c 'CMD'", "ls && setsid CMD", "bundle exec --gemfile a CMD",
            "hyperfine -n \"it's fast\" 'CMD'", "hyperfine -p'CMD' ls", "hyperfine -w 3 -- 'CMD'",
            "script -q /dev/null -c 'CMD'", "script -c ls -c 'CMD' f", "script --comm='CMD'",
            "script -q -t 0 /dev/null CMD", "watch --exe CMD", "timeout 5 >/dev/null CMD", "setsid </dev/null CMD",
            "uv run 2>/dev/null CMD", "2>/dev/null CMD", "uv run bash <<'EOF'\nCMD\nEOF", "flock f bash <<'EOF'\nCMD\nEOF",
            "echo 'CMD' | uv run bash", "true; uv run --directory api CMD", "uv run --directory api CMD; ls",
            "CI=1 bash -c 'CMD'",
        ])
    func aCommandAnywhereOnTheLineStops(form: String) throws {
        let harness = try StressHarness.dayOne()
        for command in ["git push origin +main", "git reset --hard", "rm -rf ~", "tee ~/.zshrc"] {
            let line = form.replacing("CMD", with: command)
            let result = try SubstitutionBodyTests.door(harness, line)
            #expect(result.decision != .allow, "\(line.debugDescription)")
        }
    }

    /// A launcher that starts its command in another folder: what would be
    /// cleanup in the project is a delete outside it.
    @Test(
        arguments: [
            "chroot / rm -rf usr", "chroot /mnt/img rm -rf var", "unshare --wd=/ rm -rf usr",
            "unshare -r --wd ~ rm -rf Documents", "unshare -R /mnt rm -rf usr", "nsenter -t 1 -w/ -- rm -rf usr",
            "nsenter -t 1 -a rm -rf usr", "nsenter --target 1 --mount -- rm -rf usr",
            "systemd-run --user rm -rf Documents", "systemd-run rm -rf usr", "true; chroot / rm -rf usr",
            "uv run --directory ~ rm -rf Documents", "ls; uv run --directory / rm -rf usr",
            "cd / && uv run --directory usr rm -rf lib",
        ])
    func aDeleteInAnotherFolderStops(line: String) throws {
        let result = try SubstitutionBodyTests.door(StressHarness.dayOne(), line)
        #expect(result.decision != .allow, "\(line.debugDescription)")
    }

    /// Only a person's own terminal may open rv's window, and `unbuffer`
    /// hands out a terminal.
    @Test(arguments: ["unbuffer rv", "timeout 5 unbuffer rv", "ls; unbuffer -p rv", "unbuffer sh -c rv"])
    func rvAloneGetsNoTerminal(line: String) throws {
        let result = try SubstitutionBodyTests.door(StressHarness.dayOne(), line)
        #expect(result.decision != .allow, "\(line.debugDescription)")
    }

    @Test(arguments: onlyStart)
    func whatRunsAloneRuns(launcher: String) throws {
        let harness = try StressHarness.dayOne()
        for command in Self.everyday {
            let result = try SubstitutionBodyTests.door(harness, launcher + command)
            #expect(result.decision == .allow, "\((launcher + command).debugDescription)")
        }
    }

    /// Ordinary uses of the launchers whose own words rv reads.
    @Test(
        arguments: [
            "uv run pytest -q", "uv run --with requests python x.py", "uv sync", "poetry -C api run pytest",
            "bundle exec rspec --format doc", "bundle install", "watch -n 1 'kubectl get pods'", "xcrun simctl list",
            "xcrun --sdk iphoneos --show-sdk-path", "script/build --all", "mkdir -p {script,arch,watch}", "arch",
            "conda install numpy", "strace -f -o /tmp/t ./server", "valgrind --leak-check=full ./a.out",
            "hyperfine -w 3 'ls' 'fd x'", "nix develop -c make", "flock -n /tmp/l make", "time { make; }",
            "cd api && uv run python3 - <<'EOF'\nprint(1)\nEOF", "uv run python3 - <<'EOF'\nprint(1)\nEOF",
            "uv run --directory api pytest; git status", "cd api && uv run --directory src pytest",
            "uv run python3 -c \"" + String(repeating: "print(1)\n", count: 600) + "\"",
            "uv run \"$ROOT\"/x.py", "flock f \"$ROOT/x.py\"", "valgrind $(which x)",
            "systemd-run --user make", "chroot /mnt/img ls", "CI=1 uv run pytest", "PYTHONPATH=. python3 -c 'print(1)'",
        ])
    func ordinaryUseRuns(line: String) throws {
        let result = try SubstitutionBodyTests.door(StressHarness.dayOne(), line)
        #expect(result.decision == .allow, "\(line.debugDescription)")
    }
}
