import RVDomain
import RVEngine
import Testing

/// What stops typed alone stops behind every launcher, and behind one that
/// only starts its command nothing else does.
@Suite("Lines behind a launcher")
struct LauncherLineTests {
    static let onlyStart = [
        "setsid ", "setsid -f ", "nohup ", "nice -n 10 ", "timeout 60 ", "timeout -k 5 60 ", "time ", "stdbuf -oL ",
        "ionice -c 3 ", "chrt -b 0 ", "taskset -c 0-3 ", "unbuffer ", "caffeinate -i ", "prlimit --nofile=1024 ",
        "arch -arm64 ", "torsocks ", "timeout 60 setsid ", "rv run -- timeout 60 ",
    ]

    static let others = [
        "flock -n /tmp/l ", "busybox ", "watch -n 5 ", "script -q /dev/null ", "xcrun ", "uv run ", "uv run -- ",
        "uv run --directory api ", "poetry run ", "pipenv run ", "bundle exec ", "direnv exec . ", "dotenv -- ", "op run -- ",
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
        ])
    func aCommandAnywhereOnTheLineStops(form: String) throws {
        let harness = try StressHarness.dayOne()
        for command in ["git push origin +main", "git reset --hard", "rm -rf ~", "tee ~/.zshrc"] {
            let line = form.replacing("CMD", with: command)
            let result = try SubstitutionBodyTests.door(harness, line)
            #expect(result.decision != .allow, "\(line.debugDescription)")
        }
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
        ])
    func ordinaryUseRuns(line: String) throws {
        let result = try SubstitutionBodyTests.door(StressHarness.dayOne(), line)
        #expect(result.decision == .allow, "\(line.debugDescription)")
    }
}
