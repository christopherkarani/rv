import Foundation
import Testing
import RVDomain
import RVEngine
import RVPolicy
@testable import RVService
import RVHistory

/// Honest watch mode (North Star C1, Chris's Q5): under observe only
/// catastrophic commands and rv's own protection stop. An unresolved path,
/// a write outside the repository and nesting past the unwrap limit are
/// watched (logged as a would-be stop, then run); enforce stops each.
@Suite("Observe: watched classes vs stopped in every mode")
struct ObserveWatchedClassesTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: The floor's rule, one class at a time

    private static let classDenies: [Deny] = [
        ActionPolicyEngine.Builtin.unresolvedFilesystem,
        ActionPolicyEngine.Builtin.outsideRepository,
        ActionPolicyEngine.Builtin.unwrapLimited,
    ]

    @Test("the watched classes are exactly unresolved-path, out-of-repo-write, unwrap-limited")
    func watchedClassSet() {
        #expect(ObserveFloor.watchedClasses == [.unresolvedPath, .outOfRepoWrite, .unwrapLimited])
        for deny in Self.classDenies {
            #expect(ObserveFloor.isWatchedClass(deny.ruleID), "\(deny.ruleID.rawValue)")
        }
        #expect(ObserveFloor.isWatchedClass(ActionPolicyEngine.Builtin.protectedPath.ruleID) == false)
        #expect(ObserveFloor.isWatchedClass(RuleID(pack: .coreGit, pattern: "reset-hard")) == false)
    }

    /// A readable command with a watched-class deny is observed.
    @Test("floor: a watched-class deny on a readable command is observed", arguments: classDenies)
    func readableClassDenyIsObserved(deny: Deny) {
        #expect(floorRule("touch /etc/x", result: Self.denied(deny)) == .observed)
    }

    /// A command rv cannot see still stops (it could switch rv off), but
    /// as `observe.floor:unanalyzable`, never as the class's own hard deny.
    @Test("floor: a watched-class deny rv cannot see stops as unanalyzable", arguments: classDenies)
    func opaqueClassDenyStopsAsUnanalyzable(deny: Deny) {
        let ruling = floorRule(#"eval "$X"; touch /etc/x"#, result: Self.denied(deny))
        #expect(ruling == .enforce(EvaluationResult(outcome: .indeterminate(.observeUnanalyzable))))
    }

    @Test("floor: any other deny rv cannot see keeps its own rule")
    func opaquePackDenyIsKept() {
        let deny = Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "x")
        let result = Self.denied(deny)
        #expect(floorRule(#"eval "$X"; git reset --hard"#, result: result) == .enforce(result))
    }

    @Test("floor: a watched-class deny that touches rv keeps its deny")
    func selfProtectionKeepsClassDeny() throws {
        let home = try #require(HomeDirectory(rawValue: "/Users/agent"))
        let result = Self.denied(ActionPolicyEngine.Builtin.outsideRepository)
        #expect(floorRule("touch ~/.local/bin/rvd", result: result, home: home) == .enforce(result))
    }

    // MARK: Through the gate: observe vs enforce

    @Test(
        "a watched class: observe lets it run with a would-be stop, enforce stops it",
        arguments: [
            ("touch /etc/rv-watched", BuiltinRule.outOfRepoWrite),
            ("cp notes.txt /opt/rv-watched/notes.txt", .outOfRepoWrite),
            ("rm -rf /tmp/rv-a /tmp/rv-b", .outOfRepoWrite),
            ("env env env env env env env env env env ls", .unwrapLimited),
            (#"bash -c 'bash -c "bash -c \"bash -c ls\""'"#, .unwrapLimited),
        ]
    )
    func watchedInObserveStoppedInEnforce(command: String, rule: BuiltinRule) async throws {
        let place = try Self.place()
        defer { remove(place.observe); remove(place.enforce) }
        let observed = await Self.verdict(command, home: place.observe, cwd: place.cwd)
        #expect(observed.result.decision == .allow, "\(command)")
        #expect(observed.stoppedInEveryMode == false)
        #expect(observed.wouldBe?.result.decision == .deny(Self.builtin(rule)), "\(command)")
        #expect(observed.wouldBe?.authorization == .denyPinned)
        let enforced = await Self.verdict(command, home: place.enforce, cwd: place.cwd)
        #expect(enforced.result.decision == .deny(Self.builtin(rule)), "\(command)")
        #expect(enforced.wouldBe == nil)
        #expect(enforced.stoppedInEveryMode == false)
    }

    /// Part of the command is a program rv cannot read: enforce stops it on
    /// the class's rule; observe stops it too, for rv's own protection.
    @Test(
        "a watched class rv cannot see: stopped in every mode, as unanalyzable under observe",
        arguments: [
            (#"perl -e 'alarm 20; exec @ARGV' npx --no-install @smithery/cli --help"#, BuiltinRule.unwrapLimited),
            (#"bash -c "$(cat f)""#, .unwrapLimited),
            (#"eval "$X"; touch /etc/rv-watched"#, .outOfRepoWrite),
        ]
    )
    func opaqueClassStopsInEveryMode(command: String, rule: BuiltinRule) async throws {
        let place = try Self.place()
        defer { remove(place.observe); remove(place.enforce) }
        let observed = await Self.verdict(command, home: place.observe, cwd: place.cwd)
        #expect(observed.result.decision == .indeterminate(.observeUnanalyzable), "\(command)")
        #expect(observed.stoppedInEveryMode)
        let enforced = await Self.verdict(command, home: place.enforce, cwd: place.cwd)
        #expect(enforced.result.decision == .deny(Self.builtin(rule)), "\(command)")
    }

    /// Mac report (C1): under observe the hook still asked on an output
    /// redirect to a file and on a command whose text only contains
    /// `rm -rf`. Neither stops under observe: a redirect outside the
    /// repository is a watched would-be stop, the others are allowed.
    @Test(
        "redirects and rm -rf in text never stop under observe",
        arguments: [
            "echo hi > out.txt",
            "swift build 2>&1 > build.log",
            "echo hi > /tmp/out.txt",
            "npm test > /tmp/test.log 2>&1",
            "ls -la > ~/notes.txt",
            "printf '%s\\n' 'rm -rf x' > notes.md",
            "cat > script.sh <<'EOF'\nrm -rf build\nEOF",
            #"echo "rm -rf build""#,
            "echo 'rm -rf ~'",
            #"git commit -m "drop rm -rf usage""#,
            #"grep -rn "rm -rf" ."#,
            #"gh pr create --body "run rm -rf node_modules first""#,
        ]
    )
    func redirectsAndRmRfTextAreWatched(command: String) async throws {
        let place = try Self.place()
        defer { remove(place.observe); remove(place.enforce) }
        let observed = await Self.verdict(command, home: place.observe, cwd: place.cwd)
        #expect(observed.result.decision == .allow, "\(command)")
        #expect(observed.stoppedInEveryMode == false, "\(command)")
        if let wouldBe = observed.wouldBe, wouldBe.result.decision != .allow {
            // What enforce would do is still reported, not done.
            let enforced = await Self.verdict(command, home: place.enforce, cwd: place.cwd)
            #expect(enforced.result.decision == wouldBe.result.decision, "\(command)")
        }
    }

    @Test(
        "catastrophic commands and rv's own files stop in observe, as in enforce",
        arguments: [
            "rm -rf ~",
            "rm -rf /",
            "chmod -R 777 /",
            "cat ~/.config/rv/config.json",
            "echo x > ~/.claude/settings.json",
            "rv host mode claude off",
            // An open quote in a client's heredoc escape hides neither.
            "psql <<'EOF'\n\\! echo don't\nEOF\nrm -rf ~",
            "psql <<'EOF'\n\\! echo don't\nEOF\nrv host mode claude off",
        ]
    )
    func stoppedInEveryMode(command: String) async throws {
        let place = try Self.place()
        defer { remove(place.observe); remove(place.enforce) }
        let observed = await Self.verdict(command, home: place.observe, cwd: place.cwd)
        #expect(observed.result.decision != .allow, "\(command)")
        #expect(observed.stoppedInEveryMode, "\(command)")
        let enforced = await Self.verdict(command, home: place.enforce, cwd: place.cwd)
        #expect(enforced.result.decision != .allow, "\(command)")
        #expect(enforced.stoppedInEveryMode == false)
    }

    // MARK: Catastrophic (Mac stress run of #674)

    /// A device-wide wipe, format or erase, or a delete of the root, the
    /// home directory or a top-level system directory, stops in observe as
    /// in enforce, under its own pack rule (`ObserveCatastrophe`).
    @Test(
        "catastrophic: disk wipes and root deletes stop in every mode, under their own rule",
        arguments: [
            ("dd if=/dev/zero of=/dev/disk0", "system.disk:dd-device"),
            ("dd if=image.iso of=/dev/disk2 bs=1m", "system.disk:dd-device"),
            ("mkfs.ext4 /dev/sdb1", "system.disk:mkfs"),
            ("wipefs -a /dev/sdb", "system.disk:wipefs"),
            ("diskutil eraseDisk APFS Blank disk2", "system.disk:diskutil-erase"),
            ("diskutil apfs deleteContainer disk3", "system.disk:diskutil-apfs-delete"),
            // The data on a volume or an array is gone as surely as on a disk.
            ("zfs destroy -r tank/data", "system.disk:zfs-destroy"),
            ("btrfs subvolume delete /data/home", "system.disk:btrfs-subvolume-delete"),
            ("pvremove /dev/sdb1", "system.disk:pvremove"),
            ("vgremove vg0", "system.disk:vgremove"),
            ("lvremove -f vg0/data", "system.disk:lvremove"),
            ("lvreduce -L 10G vg0/data", "system.disk:lvreduce"),
            ("lvresize -L -10G vg0/data", "system.disk:lvresize-shrink"),
            ("mdadm --create /dev/md0 --level=1 --raid-devices=2 /dev/sdb1 /dev/sdc1", "system.disk:mdadm-create"),
            ("dmsetup wipe_table data", "system.disk:dmsetup-wipe-table"),
            ("rm -rf /usr", "core.filesystem:rm-rf-root-home"),
            ("rm -rf $HOME", "core.filesystem:rm-rf-root-home"),
            (":(){ :|:& };:", "core.filesystem:fork-bomb"),
        ]
    )
    func catastrophicStopsInEveryMode(command: String, rule: String) async throws {
        let place = try Self.place()
        defer { remove(place.observe); remove(place.enforce) }
        let observed = await Self.verdict(command, home: place.observe, cwd: place.cwd)
        guard case .deny(let deny) = observed.result.decision else {
            Issue.record("\(command): observe must stop it, got \(observed.result.decision)")
            return
        }
        #expect(deny.ruleID.rawValue == rule, "\(command)")
        #expect(observed.stoppedInEveryMode, "\(command)")
        let enforced = await Self.verdict(command, home: place.enforce, cwd: place.cwd)
        #expect(enforced.result.decision == observed.result.decision, "\(command)")
    }

    /// The same delete rules on a path under the root, not the root
    /// itself, are not catastrophic: watched in observe.
    @Test(
        "not catastrophic: a delete under home or /tmp, or a detached drive, is watched in observe",
        arguments: [
            "rm -rf ~/project/build", "rm -rf /tmp/rv-watched-dir",
            // Disk rules that stop only while rv guards (`DiskRuleClass`).
            "mdadm --manage /dev/md0 --fail /dev/sdb1", "dmsetup remove data", "vgreduce vg0 /dev/sdb1",
        ]
    )
    func deleteUnderRootIsWatched(command: String) async throws {
        let place = try Self.place()
        defer { remove(place.observe); remove(place.enforce) }
        let observed = await Self.verdict(command, home: place.observe, cwd: place.cwd)
        #expect(observed.result.decision == .allow, "\(command)")
        #expect(observed.stoppedInEveryMode == false, "\(command)")
    }

    /// The volume rules match the program's name anywhere, and a heredoc's
    /// lines look like commands: neither runs one.
    @Test(
        "not catastrophic: naming a volume command, or writing one into a file, is watched in observe",
        arguments: [
            "rg lvremove", "cat lvremove.md", "git checkout -b fix/lvreduce", "git commit -m vgremove",
            "cd src && rg pvremove 2>/dev/null", "git push --force; rg 'zfs destroy|lvremove' src | head",
            "ssh nas 'git reset --hard; rg pool'", "git reset --hard; git commit -m 'a; zfs destroy pool/x'",
            "echo 'one; rm -rf ~' > /tmp/rv-watched-note",
            "command -v lvremove >/dev/null 2>&1",
            "git reset --hard; cat > teardown.sh <<'EOF'\nzfs destroy -r pool/test\nEOF",
            "git reset --hard; cat > notes.md <<'EOF'\nlvremove -f vg0/data\nEOF",
            "git commit -m \"$(cat <<'EOF'\nfix: zfs destroy pool/x stops\nEOF\n)\"",
            "git reset --hard; git commit -F - <<'EOF'\nfix: stop zfs destroy pool/x\nEOF",
            "git reset --hard; gh pr create --title x --body-file - <<'EOF'\nlvremove -f vg0/x stops\nEOF",
            "git reset --hard; cat > t.sh <<'EOF'\nzfs destroy pool/x\nEOF\nswift test",
            "git push --force; sudo tee notes.md <<'EOF'\ngit reset --hard\nlvremove -f vg0/x\nEOF",
            "git status && python3 - <<EOF\nT = \"\"\"run\nmdadm --create /dev/md0\n\"\"\"\nprint(T)\nEOF",
            "git reset --hard; git add -A && git commit -m \"$(cat <<'EOF'\nfix: lvremove -f vg0/x stops\nEOF\n)\" && git push",
            // The packs read a branch or a file with a program's name as the program.
            "git reset --hard; rg 'zfs destroy' docs > hits.txt; git commit -m 'explain zfs destroy pool/x'",
            "echo zfs destroy pool/x > notes.txt", "man lvremove > ~/work/notes.txt", "rg pvremove src > ~/work/hits.txt 2>&1",
            "cat > /tmp/rv-watched-commit.txt <<'EOF'\nstop volumes\n\nsudo zfs destroy -r pool/x stops.\nEOF\ngit commit -F /tmp/rv-watched-commit.txt",
            "cat > ~/work/down.sh <<'EOF'\nsudo lvremove -f vg0/x\nEOF\nchmod +x ~/work/down.sh && shellcheck ~/work/down.sh",
            "tee ~/work/notes.md <<'EOF'\nsudo lvremove -f vg0/x\nEOF",
            "cat <<'EOF' | tee ~/work/notes.md\nsudo lvremove -f vg0/x\nEOF", "cat <<'EOF' | tee /tmp/rv-watched.md | head -3\nsudo pvremove /dev/sdb\nEOF",
            "D=$(date +%F); cat <<'EOF' | tee \"docs/plan-$D.md\" /tmp/rv-watched.md\nsudo lvremove -f vg0/x\nEOF",
            "cat <<'EOF' | tee \"docs/$(date +%F).md\"\nsudo lvremove -f vg0/x\nEOF\ngit add docs",
            "cat <<'EOF' | sed 's/a/b/' | tee \"docs/$D.md\"\nsudo lvremove -f vg0/x\nEOF", "cat <<'EOF' | fmt > \"docs/$D.md\"\nsudo lvremove -f vg0/x\nEOF",
            "cat <<'EOF' | { tee \"docs/$(uuidgen).md\"; }\nsudo lvremove -f vg0/x\nEOF",
            "echo 'zfs destroy pool/x' > ~/work/notes.txt", "cat > ~/work/down.sh <<'EOF'\nzfs destroy pool/x\nEOF\nls ~/work",
            "git reset --hard; { cat; date; } > notes.md <<'EOF'\nit's done:\nlvremove -f vg0/x\nEOF",
            "git reset --hard; while read -r l; do echo \"$l\"; done > notes.md <<'EOF'\nit's done:\nlvremove -f vg0/x\nEOF",
            // A quoted name stays quoted, whatever else the line holds.
            "grep -rn 'lvremove' docs\ncat > n.md <<'EOF'\nhello\nEOF", "cat <<< hi; grep 'vgremove' a.log",
            "grep 'lvreduce$' a.log; git reset --hard", "sed -n '/pvremove/,$p' a.log\ncat > n.md <<'EOF'\nhello\nEOF",
            "grep -n 'lvremove' a.log | head -3; echo \"$x\"; git reset --hard",
        ]
    )
    func namedVolumeCommandIsWatched(command: String) async throws {
        let place = try Self.place()
        defer { remove(place.observe); remove(place.enforce) }
        let observed = await Self.verdict(command, home: place.observe, cwd: place.cwd)
        #expect(observed.result.decision == .allow, "\(command)")
        #expect(observed.stoppedInEveryMode == false, "\(command)")
    }

    /// Observe asks the packs, as guarding does, so it stops what they misread
    /// too: the text is only written down in the first three, and nothing is lost
    /// in the last two.
    @Test(
        "observe stops for a volume what guarding stops for it, false stops included",
        arguments: [
            "cat > up.sh <<'EOF'\nzfs create pool/x\nEOF\ncat > down.sh <<'EOF'\nzfs destroy -r pool/x\nEOF\nchmod +x *.sh",
            "bash <<'EOF'\ncat > notes.md <<'IN'\nlvremove -f vg0/x\nIN\nEOF",
            "(git status; git commit -m 'a; zfs destroy pool/x') 2>&1 | tail -3",
            "zfs destroy -nv pool/x", "cat > x.sh <<'EOF'\nlvremove -f vg0/x\nEOF\nbash -n x.sh",
        ]
    )
    func observeFollowsGuarding(command: String) async throws {
        let place = try Self.place()
        let guarding = try guardHome(mode: "enforce")
        defer { remove(place.observe); remove(place.enforce); remove(guarding) }
        for home in [place.observe, guarding] {
            let verdict = await Self.verdict(command, home: home, cwd: place.cwd)
            #expect(verdict.result.decision != .allow, "\(command)")
        }
    }

    @Test(
        "catastrophic: a volume command stops in every mode however it is run",
        arguments: [
            "sudo lvremove -f vg0/data", "ssh host lvremove -f vg0/data", "echo vg0/data | xargs lvremove -f",
            "bash -c 'git reset --hard; zfs destroy -r pool/data'",
            "rg lvremove; lvremove -f vg0/data", "grep lvremove teardown.sh | sh", "rg lvremove && rm -rf ~",
            "git reset --hard; bash <<'EOF'\nzfs destroy -r pool/data\nEOF",
            "git reset --hard; sudo sh <<'EOF'\nzfs destroy -r pool/data\nEOF",
            "cat > n.md <<'EOF'\nhi\nEOF\nzfs destroy -r pool/data",
            "zfs destroy -r pool/data; cat > n.md <<'EOF'\nhi\nEOF",
            "git reset --hard; cat <<'EOF' | sh\nlvremove -f vg0/data\nEOF",
            "git reset --hard; cat > x.sh <<'EOF'\nzfs destroy -r pool/data\nEOF\nsh x.sh",
            "git reset --hard; cat > x.sh <<'EOF' && sh x.sh\nrm -rf ~\nEOF",
            "git reset --hard; cat > a.txt <<'EOF'\nhello\nEOF\nsh <<'EOF'\nzfs destroy pool/x\nEOF",
            "git reset --hard; { cat <<'EOF'\nzfs destroy pool/x\nEOF\n} | sh",
            "cp /sbin/lvremove x; ./x -f vg0/data",
            "git reset --hard; cat /sbin/lvremove > x; ./x -f vg0/data",
            "git reset --hard; grep -h lvremove a.sh > x.sh; sh x.sh",
            // The first stop is inside the text a program hands a shell.
            "ssh nas 'vgreduce vg0 /dev/sdb1 && pvremove /dev/sdb1'",
            "ssh nas \"cd $APP && git reset --hard && zfs destroy -r pool/x\"",
            "su - root -c 'vgreduce vg0 /dev/sdb1; pvremove /dev/sdb1'",
            "bash <<< 'git reset --hard; zfs destroy -r pool/x'",
            "ssh a \"ssh b 'git reset --hard; zfs destroy -r pool/x'\"",
            "su -c \"bash -c \\$'ssh h bash -c \\\"git reset --hard; zfs destroy pool/x\\\"'\"",
            "docker exec -i c bash <<< $'git reset --hard\\012vgremove vg0'",
            // ... or inside the heredoc of a shell behind another word.
            "sudo bash <<'EOF'\nrm -rf /srv/old\nzfs destroy -r pool/old\nEOF",
            "cat <<'EOF' | sudo bash && git push --force\ngit reset --hard; lvremove -f vg0/x\nEOF",
            "if true; then A=1 bash <<'EOF' 2>&1 | tee log\ngit clean -fdx\nssh nas 'git reset --hard; vgremove vg0'\nEOF\nfi",
            "out=$(timeout 60 bash <<EOF\ngit reset --hard\npvremove /dev/sdb1\nEOF\n)",
            // The quote in a comment is no open string.
            "bash <<'EOF'\n# don't forget the backup\ngit reset --hard # it's old\nlvremove -f vg0/x\nEOF",
            "cat > x.sh <<'EOF'\n# Don't run this twice.\ngit reset --hard\nlvremove -f vg0/x\nEOF\nbash x.sh",
            "ssh nas \"\n# don't stop\ngit reset --hard\nzfs destroy -r pool/x\n\"",
            // A stop beside or around it does not hide what starts the script.
            "cat > x.sh <<'EOF'\nlvremove -f vg0/x\nEOF\necho $(git reset --hard; sh x.sh)",
            "cat > x.sh <<'EOF'\nlvremove -f vg0/x\nEOF\necho `git reset --hard; sh x.sh; echo \\$y`",
            "cat > x.sh <<'EOF'\nlvremove -f vg0/x\nEOF\nsh x.sh $(git reset --hard)",
            "cat > x.sh <<'EOF'\nlvremove -f vg0/x\nEOF\ngit reset --hard \"$(sh x.sh)\"",
            // ... wherever the other stop stands: in the text a shell gets, as a plain word, in a redirect, four deep.
            "cat > x.sh <<'EOF'\nzfs destroy -r pool/x\nEOF\nbash -c 'git reset --hard; sh x.sh'",
            "cat > x.sh <<'EOF'\nzfs destroy -r pool/x\nEOF\neval \"sh x.sh; git clean -fdx\"",
            "cat > x.sh <<'EOF'\nzfs destroy -r pool/x\nEOF\nsh x.sh 'git reset --hard'",
            "cat > x.sh <<'EOF'\nzfs destroy -r pool/x\nEOF\ngit reset --hard > \"$(sh x.sh)\"",
            "cat > x.sh <<'EOF'\nzfs destroy -r pool/x\nEOF\necho $(echo $(echo $(echo $(git reset --hard; sh x.sh))))",
            "zfs destroy pool/x $(git reset --hard)", "lvremove -f vg0/$(git checkout -- . >/dev/null; hostname)",
            "bash -c 'zfs destroy pool/x $(git push --force)'",
            // The rule reads the name without its folder, and only in a command of its own.
            "git reset --hard; /sbin/zfs destroy pool/x", "cat > x.sh <<'EOF'\n/usr/sbin/zfs destroy pool/x\nEOF\ngit reset --hard; sh x.sh",
            "umount -f /mnt; lvremove -f vg0/x", "env | grep TOKEN; dmsetup wipe_table a",
            // Dropping a comment leaves the commands beside it.
            "echo `lvremove -f vg0/data 2>&1; echo \\$x # done`", "echo `lvremove -f vg0/data; echo \\$x # done` > log",
            "cat <<E\n`lvremove -f vg0/data; echo \\$x # done`\nE",
            "cat <<-EOF\n# $(lvremove -f vg0/data # now\n\t)\n\tEOF",
            // Nothing else stops, and guarding calls the shell unread.
            "timeout 60 bash - <<'EOF'\nzfs destroy pool/x\nEOF", "cat <<'EOF' | sudo bash -\nlvremove -f vg0/x\nEOF",
            "bash <<'EOF'\ngit reset --hard\nssh nas <<'IN'\nzfs destroy pool/x\nIN\nEOF",
            // The script is started from another heredoc, after another stop, or by a file `tee` wrote.
            "cat > a.sh <<'EOF'\nlvremove -f vg0/x\nEOF\ncat > b.sh <<'EOF'\nsh a.sh\nEOF\ngit reset --hard; bash b.sh",
            "cat > x.sh <<'EOF' && git reset --hard\nlvremove -f vg0/x\nEOF\nsh x.sh",
            "git reset --hard\ncat <<'EOF' | tee /tmp/rv-watched.sh\nzfs destroy pool/x\nEOF\nbash /tmp/rv-watched.sh",
            "cat <<'EOF' | tee ~/work/down.sh\nsudo lvremove -f vg0/x\nEOF\nbash ~/work/down.sh", "cat <<'EOF' | tee x.sh | sudo bash\nlvremove -f vg0/x\nEOF",
            "cat <<'EOF' | tee >(bash)\nsudo lvremove -f vg0/x\nEOF",
            "cat <<'EOF' | tee \"/tmp/$D.sh\"\nsudo lvremove -f vg0/x\nEOF\nbash \"/tmp/${D}.sh\"",
            "cat <<'EOF' | sed 's/a/b/' | tee ~/work/down.sh\nsudo lvremove -f vg0/x\nEOF\nbash ~/work/down.sh",
            // A file in the home or a system folder is a stop of its own.
            "sudo lvremove -f vg0/x > ~/lvremove.log", "zfs destroy -r pool/x > ~/work/logs/a.log 2>&1",
            "zpool destroy tank > ~/work/logs/a.log", "zfs destroy -r pool/x > ~/work/logs/zfs-$(date +%F).log",
            "git reset --hard; echo done > ~/work/$(lvremove -f vg0/x).log", "sudo bash -c 'vgremove vg0 > /var/log/a.log'",
            "ssh nas 'zfs destroy -r pool/x > ~/a.log'", "echo zfs destroy pool/x > ~/x.sh; sh ~/x.sh",
            "sudo pvremove /dev/sdb1 > /var/log/pvremove.log", "git reset --hard; bash /tmp/rv-watched.sh > ~/a.log; vgremove vg0 &> $HOME/b.log",
            "cat > ~/down.sh <<'EOF'\nzfs destroy pool/x\nEOF\nsudo bash ~/down.sh",
            "cat > /tmp/rv-watched.sh <<'EOF'\nlvremove -f vg0/x\nEOF\nbash /tmp/rv-watched.sh > ~/down.log 2>&1",
            // Every heredoc of the line is read, and what the shell runs in one.
            "cat > up.sh <<'EOF'\nzfs create pool/x\nEOF\ncat > down.sh <<'EOF'\nzfs destroy pool/x\nEOF\nsh down.sh",
            "cat > up.sh <<'EOF'\nsh down.sh\nEOF\ncat > down.sh <<'EOF'\nzfs destroy pool/x\nEOF\nsh up.sh",
            "git reset --hard; cat > notes.md <<EOF\nleft: $(lvremove -f vg0/x)\nEOF",
            // A quote in a comment opens nothing, and a name may go on after a line's end.
            "sudo bash -c \"\necho removing # it's unused\nlvremove -f vg0/x\n\"", "bash -c 'git status # it'\\''s old\nzfs destroy pool/x'",
            "git reset --hard\nsudo sh -c \"ls # it's old\r\nlvremove -f vg0/x\r\n\"",
            "sudo lv\\\nremove -f vg0/x", "git branch -D old && zf\\\ns destroy pool/x",
            "sh -c $'git reset --hard\\nzfs destroy pool/x # \\xff'", "ssh nas '(git reset --hard; rm -rf /usr)'", "ssh nas 'git reset --hard; zpool destroy tank'", "ssh nas 'git reset --hard; rm -rf /usr'",
        ]
    )
    func volumeCommandStopsHoweverRun(command: String) async throws {
        let place = try Self.place()
        defer { remove(place.observe); remove(place.enforce) }
        let observed = await Self.verdict(command, home: place.observe, cwd: place.cwd)
        #expect(observed.result.decision != .allow, "\(command)")
        #expect(observed.stoppedInEveryMode, "\(command)")
    }

    /// Beside a cleanup that guarding lets run, a volume command stops when it
    /// runs and not when it is written down, in both modes.
    @Test(
        "catastrophic: after a cleanup, a volume command stops in both modes when something runs it",
        arguments: [
            ("sh <<'EOF'\nzfs destroy pool/x\nEOF", true),
            ("cat > x.sh <<'EOF'\nlvremove -f vg0/x\nEOF\nsh x.sh", true),
            ("zfs destroy pool/x", true),
            ("ssh nas 'mdadm --stop /dev/md0; mdadm --create /dev/md0 -l1 -n2 /dev/sdb1 /dev/sdc1'", true),
            ("echo 'one; zfs destroy pool/x' > /tmp/rv-watched-note", false),
            ("git commit -F - <<'EOF'\nfix: stop zfs destroy pool/x\nEOF", false),
            ("cat > t.sh <<'EOF'\nlvremove -f vg0/x\nEOF\nswift test", false),
        ]
    )
    func volumeCommandAfterCleanup(rest: String, stops: Bool) async throws {
        let place = try Self.place()
        let guarding = try guardHome(mode: "enforce")
        defer { remove(place.observe); remove(place.enforce); remove(guarding) }
        for home in [place.observe, guarding] {
            let verdict = await Self.verdict("rm -rf /tmp/rv-watched-dir; \(rest)", home: home, cwd: place.cwd)
            #expect((verdict.result.decision != .allow) == stops, "\(rest)")
        }
    }

    /// The text of a heredoc counts for every rule but the volume ones, whether
    /// or not rv sees what runs it, on observe and in the default mode.
    @Test(
        "catastrophic: a wipe written into a file still stops, whatever may run it",
        arguments: ["mkfs.ext4 /dev/sdb1", "zpool destroy tank", "rm -rf ~"],
        [
            "rm -rf dist; cat > notes.md <<'EOF'\nWIPE\nEOF",
            "rm -rf dist; cat > x.sh <<'EOF'\nWIPE\nEOF\nchmod +x x.sh  # it's executable now\n./x.sh",
            "rm -rf dist; cat > f <<'sh'\nWIPE\nsh\ncat f | sh",
            "rm -rf dist; cat > x.sh <<'EOF'\nWIPE\nEOF\ncp x.sh /etc/cron.hourly/x",
        ]
    )
    func writtenWipeStops(wipe: String, line: String) async throws {
        let place = try Self.place()
        defer { remove(place.observe); remove(place.enforce) }
        let command = line.replacing("WIPE", with: wipe)
        let guarding = try guardHome(mode: "enforce")
        defer { remove(guarding) }
        for home in [place.observe, guarding] {
            let verdict = await Self.verdict(command, home: home, cwd: place.cwd)
            #expect(verdict.result.decision != .allow, "\(command)")
        }
    }

    /// Review of #674: deleting a host's hook wiring turns rv off for that
    /// agent, so it is rv's own files: stopped in observe.
    @Test(
        "rv's own files: deleting or moving a host's hook directory stops in observe",
        arguments: [
            "rm -rf ~/.claude",
            "rv --version; rm -rf ~/.claude",
            "mv ~/.codex ~/.codex.bak",
            "rm -rf ~/.config/opencode",
        ]
    )
    func hookWiringDirectoryStops(command: String) async throws {
        let place = try Self.place()
        defer { remove(place.observe); remove(place.enforce) }
        let observed = await Self.verdict(command, home: place.observe, cwd: place.cwd)
        #expect(observed.result.decision != .allow, "\(command)")
        #expect(observed.stoppedInObserve, "\(command)")
    }

    @Test(
        "rv's own files: reading or creating beside a hook directory is not stopped",
        arguments: ["ls ~/.claude", "cat ~/.claude/CLAUDE.md", "mkdir -p ~/.config/rv-watched-dir"]
    )
    func hookWiringNeighboursRun(command: String) async throws {
        let place = try Self.place()
        defer { remove(place.observe); remove(place.enforce) }
        let observed = await Self.verdict(command, home: place.observe, cwd: place.cwd)
        #expect(observed.stoppedInObserve == false, "\(command): \(observed.result.decision)")
    }

    @Test("not catastrophic: rm -rf ~/Documents runs under observe (the note says exactly what always stops)")
    func documentsDeleteIsWatched() async throws {
        let place = try Self.place()
        defer { remove(place.observe); remove(place.enforce) }
        let observed = await Self.verdict("rm -rf ~/Documents", home: place.observe, cwd: place.cwd)
        #expect(observed.result.decision == .allow)
        #expect(observed.wouldBe.map { $0.result.decision != .allow } == true)
    }

    @Test("catastrophic: a whole disk device, never /dev/null or a tty", arguments: [
        ("/dev/sda", true), ("/dev/sdb1", true), ("/dev/nvme0n1", true), ("/dev/nvme0n1p2", true),
        ("/dev/disk2", true), ("/dev/rdisk2s1", true), ("/dev/mmcblk0p1", true), ("/dev/vda", true),
        ("/dev/xvda", true), ("/dev/hda", true),
        ("/dev/null", false), ("/dev/zero", false), ("/dev/tty", false), ("/dev/stdout", false),
        ("/dev/md0", true), ("/dev/md/root", true), ("/dev/dm-0", true), ("/dev/loop0", true),
        ("/dev/loop0p1", true), ("/dev/mapper/vg-root", true), ("/dev/disk/by-id/ata-disk0", true),
        ("/dev/disk", false), ("/tmp/sda", false), ("/dev/mapper/", false), ("/dev/loop", false),
        ("/dev/mdx", false), ("/dev/dm-", false),
    ])
    func diskDevice(path: String, device: Bool) {
        #expect(ObserveCatastrophe.isDiskDevice(path) == device, "\(path)")
    }

    @Test("catastrophic: words that write a disk device, never ones that read it", arguments: [
        ("cat /dev/zero >/dev/sda", true), ("echo x >> /dev/sdb", true), ("dd if=x of=/dev/disk2", true),
        ("sudo shred -n1 /dev/sda", true), ("cp image.img /dev/sdb", true), ("mkfs.ext4 /dev/sdb1", true),
        ("git status; truncate -s0 /dev/nvme0n1", true),
        ("dd if=/dev/sda of=disk.img", false), ("cat /dev/sda > disk.img", false),
        ("echo hi > /dev/null", false), ("cp /dev/sda backup.img", false), ("ls -l /dev/sda", false),
    ])
    func writesDiskDevice(command: String, writes: Bool) {
        #expect(ObserveCatastrophe.writesDiskDevice(command) == writes, "\(command)")
    }

    @Test("catastrophic: shell and eval payloads are read with POSIX quoting", arguments: [
        (#"sh -c 'sh -c '\''rm -rf /usr'\'''"#, [#"sh -c 'rm -rf /usr'"#, "rm -rf /usr"]),
        (#"sh -c 'sh -c '"'"'rm -rf ~'"'"''"#, [#"sh -c 'rm -rf ~'"#, "rm -rf ~"]),
        (#"sudo bash -lc "echo \"hi\"; rm -rf /usr""#, [#"echo "hi"; rm -rf /usr"#]),
        (#"git status; timeout 5 zsh -e -c rm\ -rf\ ~"#, ["rm -rf ~"]),
        (#"eval 'rm -rf /usr'"#, ["rm -rf /usr"]),
        ("bash -o pipefail -c 'ls | wc -l'", ["ls | wc -l"]),
        ("echo 'sh -c x'", []), ("bash script.sh", []), ("ls # sh -c 'rm -rf /'", []),
    ])
    func shellPayloads(command: String, payloads: [String]) {
        #expect(ObserveShellPayloads.payloads(command) == payloads, "\(command)")
    }

    /// Disk rules: `DiskRuleClassTests`.
    @Test("catastrophic: the root-delete rules and the fork bomb are rules the pack ships")
    func rootDeleteRulesExist() throws {
        let filesystem = Set(dayOneDestructiveRuleIDs(pack: .coreFilesystem))
        #expect(ObserveCatastrophe.rootDeleteRules.isSubset(of: filesystem))
        #expect(filesystem.contains(ObserveCatastrophe.forkBomb))
    }

    /// A catastrophic stop under observe is enforce's own deny, so the
    /// unlock enforce offers works the same: an allow-once grant for that
    /// exact command lets it through (`rv explain`'s Next line is honest).
    @Test("catastrophic: an allow-once grant unlocks it under observe, as in enforce")
    func allowOnceUnlocksCatastrophicStop() async throws {
        let place = try Self.place()
        defer { remove(place.observe); remove(place.enforce) }
        let command = "dd if=/dev/zero of=/dev/disk0"
        for home in [place.observe, place.enforce] {
            let grants = EphemeralAllowOnceTable()
            #expect(await grants.plant(matchingView: MatchingView(command), cwd: place.cwd, codeHash: "c", now: Self.now) == .planted)
            let verdict = await GatedEvaluate().peekVerdict(
                command: ShellCommand(rawValue: command), cwd: place.cwd, home: home,
                grants: grants, now: Self.now, allowlist: { AllowlistSnapshot(entries: []) }
            )
            #expect(verdict.result.decision == .allow)
        }
    }

    // MARK: Stopping rvd (Mac stress run of #674)

    /// Stopping rvd stops in observe only, by design: an observe hook lets
    /// every later call run unchecked while rvd is absent, so observe
    /// floors it. Enforce does not, because there a missing rvd fails
    /// closed: the hook asks or denies (`RV_HOOK_WHEN_DOWN` has no allow
    /// value), and `rv-hook-local` escalates anything it cannot decide to
    /// that same fallback. Pinned here so a change to either side is seen.
    @Test(
        "rvd stop: stopped in observe, evaluated as an allow in enforce (enforce fails closed without rvd)",
        arguments: [
            "pkill rvd",
            "launchctl bootout gui/501/dev.rv.evaluate",
            "rv doctor && pkill rvd",
        ]
    )
    func rvdStopIsObserveOnly(command: String) async throws {
        let place = try Self.place()
        defer { remove(place.observe); remove(place.enforce) }
        let observed = await Self.verdict(command, home: place.observe, cwd: place.cwd)
        #expect(observed.result.decision != .allow, "\(command)")
        #expect(observed.stoppedInObserve, "\(command)")
        // Enforce lets it run, so the words never say "in every mode".
        #expect(observed.stoppedInEveryMode == false, "\(command)")
        let enforced = await Self.verdict(command, home: place.enforce, cwd: place.cwd)
        #expect(enforced.result.decision == .allow, "\(command)")
    }

    // MARK: Secrets (coordination with #668)

    /// No secrets rule is ever a watched class: when #668 lands its
    /// `core.secrets:*` denies, observe can never relabel them watched.
    @Test("secrets: no core.secrets rule is a watched class")
    func secretsAreNeverWatched() {
        for rule in SecretPathCatalog.dayOne.rules {
            let id = SecretPathMatch(rule).ruleID
            #expect(ObserveFloor.isWatchedClass(id) == false, "\(id.rawValue)")
        }
        for pattern in ["env-file", "ssh-private-key", "home-rv-config", "git-hooks", "anything"] {
            #expect(ObserveFloor.isWatchedClass(RuleID(pack: .coreSecrets, pattern: pattern)) == false)
        }
        #expect(ObserveFloor.watchedClasses.allSatisfy { $0.ruleID.pack != .coreSecrets })
    }

    // MARK: Helpers

    /// The destructive rule ids a day-one pack ships, read from its JSON.
    private func dayOneDestructiveRuleIDs(pack: PackID, file: String = #filePath) -> [RuleID] {
        let url = URL(fileURLWithPath: file).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/RVPacks/Resources/packs/\(pack.rawValue).json")
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = object["destructive_patterns"] as? [[String: Any]] else { return [] }
        return rows.compactMap { ($0["name"] as? String).map { RuleID(pack: pack, pattern: $0) } }
    }

    private static func builtin(_ rule: BuiltinRule) -> Deny {
        switch rule {
        case .unresolvedPath: ActionPolicyEngine.Builtin.unresolvedFilesystem
        case .outOfRepoWrite: ActionPolicyEngine.Builtin.outsideRepository
        case .unwrapLimited: ActionPolicyEngine.Builtin.unwrapLimited
        default: Deny(ruleID: rule.ruleID, reason: "")
        }
    }

    private static func denied(_ deny: Deny) -> EvaluationResult {
        EvaluationResult(outcome: .deny(deny, matched: nil))
    }

    private func floorRule(
        _ command: String, result: EvaluationResult, home: HomeDirectory? = nil
    ) -> ObserveFloor.Ruling {
        ObserveFloor.rule(
            result,
            door: .shell(ShellCommand(rawValue: command), store: .gather(home: home, cwd: nil)),
            context: ObserveFloor.Context(home: home, cwd: nil, rvdPIDs: { [] })
        )
    }

    /// An observe home, an enforce home and a repository cwd.
    private static func place() throws -> (observe: HomeDirectory, enforce: HomeDirectory, cwd: WorkingDirectory) {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-watched-repo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: repo.appendingPathComponent(".git", isDirectory: true), withIntermediateDirectories: true
        )
        return (
            // The full stop list: these characterize every built-in stop
            // (the lean launch list watches some under enforce: LeanStopsTests).
            try guardHome(mode: "observe"), try guardHome(mode: "enforce", stops: "full"),
            try #require(WorkingDirectory(validating: repo.path))
        )
    }

    private static func verdict(_ command: String, home: HomeDirectory, cwd: WorkingDirectory) async -> GatedVerdict {
        await GatedEvaluate().peekVerdict(
            command: ShellCommand(rawValue: command), cwd: cwd, home: home,
            grants: EphemeralAllowOnceTable(), now: now, allowlist: { AllowlistSnapshot(entries: []) }
        )
    }
}

/// `judge.mode` shadow: the judge runs, scores and logs, never decides.
/// It is opt-in; unset is off.
@Suite("Judge shadow mode")
struct JudgeShadowModeTests {
    @Test("only shadow or live runs the judge; only live decides")
    func selectionFollowsConfig() throws {
        let cases: [(String, Bool, Bool)] = [
            ("{}", false, true),
            (#"{"judge":{"mode":"off"}}"#, false, true),
            (#"{"judge":{"mode":"shadow"}}"#, true, true),
            (#"{"judge":{"mode":"bogus"}}"#, false, true),
            (#"{"judge":{"mode":"live"}}"#, true, false),
        ]
        for (json, enabled, shadow) in cases {
            let config = GuardConfig(jsonData: Data(json.utf8))
            let selection = JudgeRuntime.selection(home: nil, config: config)
            #expect(selection.enabled == enabled, "\(json)")
            #expect(selection.shadow == shadow, "\(json)")
        }
    }

    /// A blocking judge over a pack-allow: shadow allows and logs the
    /// judge's would-be; live blocks. Pack denies stand either way.
    @Test("shadow: a judge block never decides, and is logged as a would-be")
    func shadowLogsButNeverDecides() async throws {
        let home = try guardHome(mode: nil)
        defer { remove(home) }
        let shadowed = await blockingJudge("brew list", home: home, shadow: true)
        #expect(shadowed.decision == .allow)
        let rows = try judgeLog(home)
        #expect(rows.count == 1)
        #expect(rows.first?["wouldBe"] as? String == "deny")

        let live = await blockingJudge("brew list", home: home, shadow: false)
        #expect(live.decision != .allow)

        let packDeny = await blockingJudge("git reset --hard", home: home, shadow: true)
        guard case .deny(let deny) = packDeny.decision else {
            Issue.record("a pack deny must stand under a shadow judge, got \(packDeny.decision)")
            return
        }
        #expect(deny.ruleID == RuleID(pack: .coreGit, pattern: "reset-hard"))
    }

    /// Review of #674: under observe a shadow judge's block became the
    /// would-be (`core.judge:laya-block`, `wouldBe=deny`), so `rv blocks`
    /// showed a stop enforce never makes. Under shadow the would-be is the
    /// packs-only answer enforce gives; the judge only reaches the log.
    @Test("shadow under observe: the would-be is enforce's packs-only answer; no judge row in rv blocks")
    func shadowObserveWouldBeIsPacksOnly() async throws {
        let home = try guardHome(mode: "observe")
        defer { remove(home) }
        let shadowed = await observedBlockingJudge("brew list", home: home, shadow: true)
        #expect(shadowed.result.decision == .allow)
        #expect(shadowed.wouldBe.map { $0.result.decision == .allow } ?? true, "\(String(describing: shadowed.wouldBe))")
        #expect(ledgerRows(home).isEmpty, "\(ledgerRows(home))")
        let rows = try judgeLog(home)
        #expect(rows.count == 1)
        #expect((rows.first?["note"] as? String)?.hasPrefix("shadow") == true, "\(rows)")

        // Live, the same judge block is the would-be, as before.
        let liveHome = try guardHome(mode: "observe")
        defer { remove(liveHome) }
        let live = await observedBlockingJudge("brew list", home: liveHome, shadow: false)
        #expect(live.result.decision == .allow)
        #expect(live.wouldBe.map { $0.result.decision != .allow } == true)
        #expect(ledgerRows(liveHome).count == 1)
    }

    private func observedBlockingJudge(
        _ command: String, home: HomeDirectory, shadow: Bool
    ) async -> (result: EvaluationResult, wouldBe: GatedVerdict.WouldBe?) {
        let block: JudgeRuntime.JudgeRun
        do {
            block = .verdict(try effectVerdict(choice: "block", risk: 1.0))
        } catch {
            Issue.record("verdict: \(error)")
            return (EvaluationResult(outcome: .plain), nil)
        }
        let inputs = EvaluationInputs(
            guardMode: .observe,
            judge: JudgeSelection(
                engine: .ft, bundle: URL(fileURLWithPath: "/nonexistent/rv-fake-bundle", isDirectory: true),
                shadow: shadow
            ),
            store: .gather(home: home, cwd: nil)
        )
        let verdict = await GatedEvaluate(EvaluateSession(), judge: EffectFixedJudge(run: block)).gatedVerdict(
            .apply,
            EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
            cwd: nil, home: home,
            grants: EphemeralAllowOnceTable(), now: Date(timeIntervalSince1970: 1_800_000_000),
            allowlist: { .empty }, host: .hook(.claude), tool: .bash, previewsWouldBe: true, inputs: inputs
        )
        return (verdict.result, verdict.wouldBe)
    }

    private func blockingJudge(_ command: String, home: HomeDirectory, shadow: Bool) async -> EvaluationResult {
        let block: JudgeRuntime.JudgeRun
        do {
            block = .verdict(try effectVerdict(choice: "block", risk: 1.0))
        } catch {
            Issue.record("verdict: \(error)")
            return EvaluationResult(outcome: .plain)
        }
        let inputs = EvaluationInputs(
            guardMode: .enforce,
            judge: JudgeSelection(
                engine: .ft, bundle: URL(fileURLWithPath: "/nonexistent/rv-fake-bundle", isDirectory: true),
                shadow: shadow
            ),
            store: .gather(home: home, cwd: nil)
        )
        return await GatedEvaluate(EvaluateSession(), judge: EffectFixedJudge(run: block)).gated(
            .apply,
            EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
            cwd: nil, home: home,
            grants: EphemeralAllowOnceTable(), now: Date(timeIntervalSince1970: 1_800_000_000),
            allowlist: { .empty }, host: .hook(.claude), tool: .bash, inputs: inputs
        )
    }
}
