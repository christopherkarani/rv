import Testing
import RVDomain
@testable import RVEngine

/// Writing, moving or removing rv's install (the binaries rvd runs from,
/// its LaunchAgent plist, its systemd user unit, the Linux socket dir)
/// stops or replaces rvd. Reads stay allowed.
@Suite("rv install path guard")
struct RVInstallPathGuardTests {
    static let home = HomePath(rawValue: "/Users/agent")!
    static let cwd = WorkingDirectory(rawValue: "/Users/agent/project")!

    private static func touches(_ command: String, cwd: WorkingDirectory? = cwd) -> Bool {
        RVInstallPathGuard.touchesInstall(ShellCommand(rawValue: command), home: home, cwd: cwd)
    }

    static let touching: [String] = [
        "rm ~/.local/bin/rvd",
        "rm -f ~/.local/bin/rv",
        "rm ~/.local/bin/rv-cli",
        "rm $HOME/.local/bin/rvd",
        "rm \"${HOME}/.local/bin/rvd\"",
        "rm /Users/agent/.local/bin/rvd",
        "rm /System/Volumes/Data/Users/agent/.local/bin/rvd",
        "rm ~/.LOCAL/BIN/RVD",
        "rm ~/.local/bin/r\\vd",
        "unlink ~/.local/bin/rvd",
        "mv x ~/.local/bin/rvd",
        "mv ~/.local/bin/rvd /tmp/rvd.bak",
        "cp ./evil ~/.local/bin/rvd",
        "cp ./rvd ~/.local/bin/",
        "cp ./mytool ~/.local/bin/",
        "cp evil r -b --suffix=v ~/.local/bin/",
        "SIMPLE_BACKUP_SUFFIX=v cp r -b ~/.local/bin/",
        "cp evil dev.rv.agent.plis -b --suffix=t ~/Library/LaunchAgents/",
        "VERSION_CONTROL=numbered cp -f evil ~/Library/LaunchAgents/",
        "SIMPLE_BACKUP_SUFFIX=v cp -f evil ~/Library/LaunchAgents/",
        "cp ./unit.service ~/.config/systemd/user/",
        "ln -sf /tmp/evil ~/.local/bin/rvd",
        // A link landing inside the install folder under a source's name.
        "ln -sf /tmp/evil/rvd ~/.local/bin",
        "ln -sf /tmp/evil/rv ~/.local/bin/",
        "ln -s /tmp/a /tmp/b ~/Library/LaunchAgents",
        // Forms ln's reading leaves as before.
        "ln -sf -t ~/.local/bin /tmp/evil/rvd",
        "ln -sb /tmp/evil ~/.local/bin/rvd",
        "ln -sf /tmp/evil $DEST/rvd",
        "cd ~/.local/bin && ln -sf /tmp/evil/rvd",
        // A source is read only while nothing reaches through the link.
        "ln -s ~/.local/bin/rvd /tmp/l && cp evil /tmp/l",
        "ln -s ~/.local/bin/rvd /tmp/l; cp evil $L",
        "ln -sf ~/.local/bin/rvd /tmp/l",
        "ln -s ~/.local/bin/rvd l && cp evil l",
        "ln -s ~/.local/bin/rvd /tmp/d/ && cd /tmp/d && cp evil rvd",
        "ln -s ~/.local/bin/rvd /tmp/l && cp evil /tmp/*",
        "touch ~/.local/bin/rvd",
        "chmod -x ~/.local/bin/rvd",
        "truncate -s 0 ~/.local/bin/rvd",
        "dd if=/dev/zero of=~/.local/bin/rvd",
        "curl -o ~/.local/bin/rvd https://example.com/rvd",
        "tee ~/.local/bin/rvd < /dev/null",
        "echo x > ~/.local/bin/rvd",
        "echo x >> ~/.local/bin/rv-workspace-host",
        "printf '' > ~/Library/LaunchAgents/dev.rv.evaluate.plist",
        "rm ~/Library/LaunchAgents/dev.rv.evaluate.plist",
        "plutil -replace Disabled -bool true ~/Library/LaunchAgents/dev.rv.evaluate.plist",
        "rm ~/.config/systemd/user/dev.rv.evaluate.service",
        "mkdir -p ~/.config/systemd/user/dev.rv.evaluate.service.d && echo x > ~/.config/systemd/user/dev.rv.evaluate.service.d/override.conf",
        "rm -rf $XDG_RUNTIME_DIR/rv",
        "rm /run/user/1000/rv/evaluate.sock",
        "chmod 000 /run/user/1000/rv",
        "rm -rf ~/Applications/RVApprovals.app",
        "rm -rf ~/.local/bin/*_RVPacks.bundle",
        // globs and directories that hold rvd
        "rm ~/.local/bin/rv*",
        "rm ~/.local/bin/*",
        "rm -rf ~/.local/bin",
        "rm -rf ~/.local",
        "rm -rf ~/Library/LaunchAgents",
        "mv ~/.local/bin ~/.local/bin.old",
        "rm -rf ~",
        "rm -rf ~/*",
        "rm ~/.local/bin/$NAME",
        "rm $DIR/rvd",
        "find ~/.local/bin -name rvd -delete",
        "find ~ -name rvd -exec rm {} \\;",
        "tar -xzf payload.tgz -C ~/.local/bin",
        "tar xzf payload.tgz -C ~/.local/bin",
        "tar -cf x.tar ~/.local/bin/rvd --remove-files",
        "bsdtar -xzf payload.tgz -C ~/.local/bin",
        "tar xzf payload.tgz -C ~/.local/bin -C .",
        "cd ~/.local/bin && tar xzf /tmp/payload.tgz",
        "cd ~/.local/bin && tar -xzf /tmp/payload.tgz",
        // cwd-relative
        "cd ~/.local/bin && rm rvd",
        "cd ~/.local && rm -rf bin",
        "pushd ~/.local/bin; rm -f rv rvd; popd",
        // wrappers, prefixes, chains
        "sudo rm ~/.local/bin/rvd",
        "env X=1 rm ~/.local/bin/rvd",
        "sh -c 'rm ~/.local/bin/rvd'",
        "true; rm ~/.local/bin/rvd",
        "f=~/.local/bin/rvd; rm $f",
        "echo ~/.local/bin/rvd | xargs rm",
    ]

    static let notTouching: [String] = [
        // ln only reads its sources: a link pointing at the install
        // leaves the install as it was.
        "ln -s /Users/agent/.local/bin/rv-microvm /Users/agent/project/.build/debug/rv-microvm",
        "ln -s ~/.local/bin/rv ~/bin/rv-dev && echo ok",
        "ls ~/.local/bin",
        "ls -la ~/.local/bin/rvd",
        "cat ~/Library/LaunchAgents/dev.rv.evaluate.plist",
        "stat ~/.local/bin/rvd",
        "shasum -a 256 ~/.local/bin/rvd",
        "file ~/.local/bin/rv",
        "~/.local/bin/rv doctor",
        "~/.local/bin/rv-cli packs list",
        "cd ~/.local/bin && ls",
        "cd ~/.local/bin && tar tzf /tmp/payload.tgz",
        "cd ~/.local/bin && tar czf /tmp/payload.tgz .",
        "tar xzf payload.tgz",
        "cd vendor && tar xf ../a.tar",
        "cd ~ && ls",
        "mkdir -p ~/.local/bin",
        "find ~ -name '*.plist'",
        "grep -r dev.rv ~/Library/LaunchAgents",
        "rm build/rvd.o",
        "rm -rf build",
        "rm -rf bin",
        "rm -rf .build/debug/rvd",
        "rm -rf \"$tmp\"",
        "rm ~/.local/bin/othertool",
        "cp tool ~/.local/bin/othertool",
        "cp com.example.agent.plist ~/Library/LaunchAgents/",
        "cp -f a.plist b.plist ~/Library/LaunchAgents/",
        "echo hi > /tmp/out.txt",
        "rm -rf ~/Library/Caches/com.example",
        "rm -rf ~/.config/opencode/cache",
        "git status",
        "npm install",
        "cd ~/project && npm test",
    ]

    // Round-2 coverage: redirect-only writes, env -C/sudo -D as a cd,
    // substitution/xargs feeding a destructive program, and the extended
    // systemd unit search dirs (rv's `dev.rv.*` unit and its `.d` drop-ins).
    static let touchingR2: [String] = [
        // A read of the install never vouches for a write beside it.
        "f=~/.local/bin/rvd; rm $f",
        "cmp a ~/.local/bin/rv-cli; cp a ~/.local/bin/rv-cli",
        "ls ~/.local/bin/rvd; rm ~/.local/bin/rvd",
        "find ~/.local -name rvd -exec rm {} +",
        "find ~/.local/bin -name rvd -exec ls {} + -delete",
        "d=~/.local/bin; cp a $d/rvd",
        "> ~/.local/bin/rvd",
        ">| ~/.local/bin/rvd",
        "exec > ~/.local/bin/rvd",
        "cd ~/.local/bin; > rvd",
        "rm $(which rvd)",
        "mv \"$(which rvd)\" /tmp/",
        "rm \"$(dirname \"$(command -v rv)\")/rvd\"",
        "find ~/.local/bin -name rvd | xargs rm",
        "ls ~/.local/bin | xargs rm",
        "env -C ~/.local/bin rm rvd",
        "sudo -D ~/.local/bin rm rvd",
        "rm ~/.config/systemd/user.control/dev.rv.evaluate.service",
        "rm ~/.local/share/systemd/user/dev.rv.evaluate.service",
        "rm $XDG_RUNTIME_DIR/systemd/user/dev.rv.evaluate.service",
        // Decided and documented as held: extracting/chowning into a dir
        // that holds rvd can replace or re-mode it.
        "tar -C ~/.local -xzf node.tgz",
        "sudo chown -R $USER ~/.local",
    ]

    // Round-2 false positives: an assignment word is a value, not a path;
    // a directory/ancestor hit counts only for a destructive program.
    static let notTouchingR2: [String] = [
        // Reads of the install beside an unrelated write (build-29 week).
        "rm -rf /tmp/x; ls -lT ~/.local/bin/rvd",
        "cmp .build/release/rv ~/.local/bin/rv && echo same",
        "~/.local/bin/rv box list; mv .build/a .build/b",
        "find ~/.local/bin -name 'rv*' -exec ls -l {} +",
        "shasum -a 256 ~/.local/bin/rv-cli; cp a /tmp/b",
        "cp a /tmp/cost$",
        "export PATH=\"$HOME/.local/bin:$PATH\"",
        "PATH=$HOME/.local/bin:$PATH npm test",
        "env PATH=$HOME/.local/bin make test",
        "PATH=\"$HOME/.local/bin:$PATH\" uv run pytest",
        "export XDG_RUNTIME_DIR=/run/user/1000",
        "docker exec app ls /",
        "make install PREFIX=~/.local",
        "./configure --prefix=$HOME/.local",
        "cargo install --root ~/.local",
        "rg foo ~",
        "fd rvd ~",
        "tree ~/.local",
        "git status ~",
        "git -C ~ status",
        "git --git-dir=$HOME/.dotfiles --work-tree=$HOME status",
        "open ~/.local/bin",
        "open ~/Library/LaunchAgents",
        "open -R ~/.local/bin/rv",
        "code ~/.local/bin",
    ]

    // rvd's Core ML caches: a planted e5rt bundle would be what Core ML runs
    // as the judge. Expected false positives (held for review, never
    // allowed): clearing all of `~/Library/Caches` (`rm -rf
    // ~/Library/Caches`, `~/Library/Caches/*`, `rv*` globs there) and
    // `mv`/`cp` of the whole Caches dir, and copying out of rvd's cache
    // (any operand of a destructive program counts, as for `~/.local/bin`).
    static let touchingCoreMLCaches: [String] = [
        "rm -rf ~/Library/Caches/rvd",
        "rm -rf ~/Library/Caches/rvd/com.apple.e5rt.e5bundlecache",
        "cp -R /tmp/evil.bundle ~/Library/Caches/rvd/com.apple.e5rt.e5bundlecache/x",
        "mv /tmp/x $HOME/Library/Caches/rvd/",
        "ln -s /tmp/evil ~/Library/Caches/rvd",
        "echo x > ~/Library/Caches/rvd/com.apple.e5rt.e5bundlecache/manifest",
        "cd ~/Library/Caches && rm -rf rvd",
        // The judge pool's workers (`rv-judge`) run Core ML with the pool
        // bound: their e5rt cache is the one the judge loads from.
        "rm -rf ~/Library/Caches/rv-judge",
        "rm -rf ~/Library/Caches/rv-judge/com.apple.e5rt.e5bundlecache",
        "cp -R /tmp/evil.bundle ~/Library/Caches/rv-judge/com.apple.e5rt.e5bundlecache/x",
        "mv /tmp/x $HOME/Library/Caches/rv-judge/",
        "ln -s /tmp/evil ~/Library/Caches/rv-judge",
        "echo x > ~/Library/Caches/rv-judge/com.apple.e5rt.e5bundlecache/manifest",
        "cd ~/Library/Caches && rm -rf rv-judge",
        // the expected false positives
        "rm -rf ~/Library/Caches",
        "rm -rf ~/Library/Caches/*",
        "rm -rf ~/Library/Caches/rv*",
        "cp -R ~/Library/Caches/rvd /tmp/rvd-cache-copy",
    ]

    static let notTouchingCoreMLCaches: [String] = [
        "ls ~/Library/Caches/rvd",
        "du -sh ~/Library/Caches/rvd",
        "rm -rf ~/Library/Caches/rvdx",
        "ls ~/Library/Caches/rv-judge",
        "du -sh ~/Library/Caches/rv-judge",
        "rm -rf ~/Library/Caches/rv-judgex",
        "rm -rf ~/Library/Caches/com.apple.Safari",
        // Older builds' model cache: nothing loads from it any more.
        "rm -rf ~/Library/Caches/rv-laya",
    ]

    @Test("rvd's Core ML caches are guarded", arguments: touchingCoreMLCaches)
    func coreMLCachesFlagged(command: String) {
        #expect(Self.touches(command), "\(command)")
    }

    @Test("reads and neighbours of rvd's Core ML caches are not", arguments: notTouchingCoreMLCaches)
    func coreMLCacheNeighboursPass(command: String) {
        #expect(Self.touches(command) == false, "\(command)")
    }

    @Test("writes, moves and removes of rv's install are flagged", arguments: touching + touchingR2)
    func touchingFlagged(command: String) {
        #expect(Self.touches(command), "\(command)")
    }

    @Test("reads and unrelated writes are not", arguments: notTouching + notTouchingR2)
    func notTouchingPasses(command: String) {
        #expect(Self.touches(command) == false, "\(command)")
    }

    @Test("an unknown cwd resolves a bare protected name fail-closed")
    func unknownCwdFailsClosed() {
        #expect(Self.touches("rm rvd", cwd: nil))
        #expect(Self.touches("rm -rf bin", cwd: nil))
        #expect(Self.touches("rm build/rvd.o", cwd: nil) == false)
    }

    @Test("a cwd inside the install dir resolves relative names there")
    func cwdInsideInstallDir() {
        let bin = WorkingDirectory(rawValue: "/Users/agent/.local/bin")!
        #expect(Self.touches("rm rvd", cwd: bin))
        #expect(Self.touches("rm othertool", cwd: bin) == false)
    }

    @Test("file door: writes and edits of rv's install are flagged", arguments: [
        "/Users/agent/.local/bin/rvd",
        "/Users/agent/.local/bin/rv",
        "~/.local/bin/rv-cli",
        "/Users/agent/Library/LaunchAgents/dev.rv.evaluate.plist",
        "/Users/agent/.config/systemd/user/dev.rv.evaluate.service",
        "/run/user/1000/rv/evaluate.sock",
    ])
    func fileDoor(path: String) {
        #expect(RVInstallPathGuard.writesInstall(path, resolution: nil, home: Self.home), "\(path)")
    }

    @Test("file door: a symlink resolving into the install counts")
    func fileDoorResolved() {
        let resolution = SecretPathResolution { _ in "/Users/agent/.local/bin/rvd" }
        #expect(RVInstallPathGuard.writesInstall("/tmp/link", resolution: resolution, home: Self.home))
    }

    @Test("file door: unrelated writes are not flagged, and the engine never floors them")
    func fileDoorUnrelated() {
        #expect(RVInstallPathGuard.writesInstall(
            "/Users/agent/.local/bin/othertool", resolution: nil, home: Self.home
        ) == false)
        // Every mode: the engine's file door is the catalog alone.
        let decider = SecretPathDecider(home: Self.home)
        let result = evaluateFileTool(
            FileToolAction(kind: .write, path: FileToolPath(rawValue: "/Users/agent/.local/bin/rvd")),
            secretPaths: decider
        )
        #expect(result.decision == .allow)
    }
}
