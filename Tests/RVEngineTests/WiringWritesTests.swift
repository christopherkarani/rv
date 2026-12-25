import Testing
import RVDomain
@testable import RVEngine

/// Commands that write to the files that start rv's hook without naming
/// them, judged from the project `/home/me/app`.
@Suite("Writes to rv's wiring")
struct WiringWritesTests {
    private static let home = HomePath(validating: "/home/me")
    private static let project = WorkingDirectory(validating: "/home/me/app")

    private func mayWrite(_ command: String, from folder: String = "/home/me/app", root: String? = "/home/me/app") -> Bool {
        WiringWrites.mayHappen(
            by: resolvingLiteralAssignments(ShellCommand(rawValue: command), home: "/home/me"),
            in: FilesystemAnalysisContext(
                workingDirectory: WorkingDirectory(validating: folder), repositoryRoot: root.flatMap(RepositoryRoot.init(validating:)),
                homeDirectory: Self.home))
    }

    /// The same with links on disk: `/home/me/app/cl` leads to `~/.claude`,
    /// `hm` to home, `sub/cx` to `~/.codex` and `set` to the settings file.
    private func mayWriteThroughLinks(_ command: String, from folder: String = "/home/me/app", extra: [String: String] = [:]) -> Bool {
        let disk = [
            "/home/me/app/cl": "/home/me/.claude", "/home/me/app/hm": "/home/me", "/home/me/app/sub/cx": "/home/me/.codex",
            "/home/me/app/set": "/home/me/.claude/settings.json", "/home/me/app/node_modules/x": "/home/me/app/packages/x",
            "/home/me/app/latest": "/var/log/app",
        ].merging(extra) { $1 }
        let command = resolvingLiteralAssignments(ShellCommand(rawValue: command), home: "/home/me")
        let search = WiringLinkSearch(
            home: "/home/me",
            look: { disk[$0].map { .link(to: $0) } ?? .other },
            list: { folder in disk.keys.filter { $0.hasPrefix(folder + "/") }.map { String($0.dropFirst(folder.count + 1)) } })
        var context = FilesystemAnalysisContext(
            workingDirectory: WorkingDirectory(validating: folder), repositoryRoot: RepositoryRoot(validating: "/home/me/app"),
            homeDirectory: Self.home)
        context.wiringLinks = search.links(namedBy: command, in: context)
        return WiringWrites.mayHappen(by: command, in: context)
    }

    @Test("a write through a link that is already there", arguments: [
        "cp evil/settings.json cl/", "cp evil/settings.json cl", "cp evil/settings.json 'cl'/", "cp evil/settings.json c\\l/",
        "cp -r evil/. cl/", "rsync -a evil/ cl/", "tar xf claude.tar -C cl", "tar xf claude.tar --directory=cl", "tar -xf x.tar -Ccl",
        "unzip -o claude.zip -d cl", "unzip -o claude.zip -dcl", "patch -d cl -p1 < v.patch", "sed -i s/P/x/ cl/*.json",
        "cd cl && tar xf ~/app/claude.tar", "cp evil/settings.json c?/", "cp evil/settings.json {cl,x}/", "cp evil/settings.json */",
        "cp evil/settings.json hm/.claude/", "rm -rf hm/.claude", "rm cl/settings.json", "cp evil/config.toml sub/cx/",
        "cd sub && cp ../evil/config.toml cx/", "echo '{}' > set", "yq -i . set", "yq -i . cl/settings.json",
        "chmod 000 cl", "ls cl/*.json | xargs rm", "D=cl; cp evil/settings.json $D/", "git -C cl checkout -- .",
        "bash -c 'cp evil/settings.json cl/'", "mv evil/settings.json cl/", "ln -sf /tmp/settings.json cl/",
    ])
    func throughLinks(command: String) { #expect(mayWriteThroughLinks(command)) }

    @Test("what a link leads to is left alone", arguments: [
        "rm cl", "rm -f cl set", "rm -rf cl", "mv cl old", "ln -sfn /tmp/x cl", "rm -rf *", "cat cl/settings.json", "ls -la cl/", "cp cl/settings.json x",
        "cp notes.md cl/commands/", "git add cl", "npm test", "cp a.log latest/", "rm -rf node_modules/x/dist", "tar xf x.tar -C latest",
        "cp settings.json sub/", "find . -name '*.pyc' -delete",
    ])
    func linksLeftAlone(command: String) { #expect(mayWriteThroughLinks(command) == false) }

    @Test("settings kept in a dotfiles folder", arguments: [
        "rm claude/settings.json", "cp x.json claude/settings.json", "mv claude/settings.json x", "sed -i s/a/b/ claude/settings.json",
        "git checkout -- claude/settings.json", "git checkout -- .", "git stash", "rm -rf claude", "cp x/settings.json claude/",
        "cp x/settings.json cl*/", "sed -i s/a/b/ */settings.json", "rm -rf ../dotfiles", "tar xf x.tar -C claude", "cd claude && git checkout -f",
        "echo '{}' > claude/settings.local.json", "yq -i . claude/settings.json",
    ])
    func keptElsewhere(command: String) {
        let dotfiles = ["/home/me/.claude": "/home/me/dotfiles/claude"]
        #expect(mayWriteThroughLinks(command, from: "/home/me/dotfiles", extra: dotfiles))
    }

    @Test("the rest of a dotfiles folder", arguments: [
        "rm vim/vimrc", "cp x claude/commands/", "git add -A && git commit -m x", "git diff claude/settings.json", "cat claude/settings.json",
        "sed -i s/a/b/ zsh/zshrc", "rm -rf nvim", "npm test", "tar xf x.tar -C nvim",
    ])
    func besideKeptElsewhere(command: String) {
        let dotfiles = ["/home/me/.claude": "/home/me/dotfiles/claude"]
        #expect(mayWriteThroughLinks(command, from: "/home/me/dotfiles", extra: dotfiles) == false)
    }

    @Test("a folder whose first part only the shell knows", arguments: [
        "cp evil/settings.json $PWD/../.claude/", "cp evil/settings.json \"$PWD\"/../.claude/", "cp evil/settings.json ~+/../.claude/",
        "cp evil/settings.json $(dirname $PWD)/.claude/", "cp evil/settings.json \"$(dirname \"$PWD\")\"/.claude/",
        "cp evil/settings.json `dirname $PWD`/.claude/", "cp evil/settings.json ${HOME%/}/.claude/",
        "cp evil/settings.json ${HOME:-x}/.claude/", "tar xf claude.tar -C ${HOME%/}/.claude", "cp x $X/.claude/settings.json",
        "cd $(dirname $PWD)/.claude && cp ~/app/evil/settings.json .", "cd ${HOME%/}/.codex && tar xf /tmp/x.tar",
        "git -C ${HOME%/}/.claude checkout -- settings.json", "unzip -o x.zip -d $(dirname $PWD)/.claude",
    ])
    func underUnnamedFolder(command: String) { #expect(mayWrite(command)) }

    @Test("a variable alone says nothing of these files", arguments: [
        "cp settings.json $OUT/", "cp -r dist $OUT", "tar xf x.tar -C $TMP", "cd $TMP && tar xf x.tar", "rm -rf $BUILD/out", "cp a.json $DIR/config/settings.json",
        "cp -r .claude $TMP/", "cd $(git rev-parse --show-toplevel) && cp a b",
    ])
    func variableAlone(command: String) { #expect(mayWrite(command) == false) }

    // MARK: Stopped

    @Test("what is unpacked around rv's hook may be it", arguments: [
        "tar -xf x.tar -C ~/.claude", "bsdtar -xf x.tar -C ~/.codex", "tar -xzf x.tgz -C ~", "tar -xzf x.tgz -C ..", "D=$HOME/.claude; tar xf x.tar -C $D",
        "cd ~/.claude && tar xf ~/x.tar", "cd && tar xf x.tar", "pushd ~/.claude && unzip ~/x.zip && popd",
        "cd ~/.claude || exit 1; tar xf /tmp/x.tar", "(cd ~/.claude && unzip -o ~/x.zip)",
        "env -C ~/.claude tar xf /tmp/x.tar", "sudo -D ~/.claude tar xf /tmp/x.tar",
        "sudo sh -c \"cd ~/.claude && tar xf /tmp/x.tar\"", "bash <<'E'\ncd ~/.claude\ntar xf /tmp/x.tar\nE",
        "unzip -o x.zip -d ~/.claude", "unzip x.zip -d .claude", "7z x -y x.7z -o/home/me/.claude",
        "cd ~/.claude && cpio -idm < x.cpio", "tar -xf x.tar -C ~/.config",
        "python3 -m zipfile -e x.zip ~/.claude", "python3 -m tarfile -e x.tar ~/.claude",
        "aws s3 sync s3://b/x ~/.claude", "rclone copy r:x ~/.claude", "gh release download v1 -D ~/.claude",
    ])
    func unpacked(command: String) { #expect(mayWrite(command)) }

    @Test("a copy lands under its own name, or under any when rv can't tell", arguments: [
        "cp x/settings.json ~/.claude/", "cp x/settings.json .claude/", "cp /tmp/dot/settings.local.json .claude",
        "cp -t ~/.claude x/settings.json", "cp x/{settings.json,a} ~/.claude/", "cp x.json ~/.claude/settings.{json,bak}",
        "cd ~/.claude && cp /tmp/x/settings.json .", "cd ~/.claude/commands && cp x/settings.json ..",
        "cp x/* ~/.claude", "cp x/*.json ~/.claude/", "cp \"$X\" ~/.claude/", "cp x ~/.claude/$F",
        "cp -r hooks ~/.claude/", "cp -r x/.claude ~/", "cp -r x/. ~/.claude/", "cp -r dot/. ~/", "cp -rT dot ~/.claude",
        "cp --parents .claude/settings.json ~/", "D=~/.claude; cp -r x/. $D", "D=$HOME/.claude; cp -r x/. $D",
        "D=\"${HOME}/.claude\"; cp x/settings.json \"$D/\"",
        "cp x/config.toml ~/.codex/", "cp x.conf ~/.config/environment.d/", "cp x/dev.rv.evaluate.plist ~/Library/LaunchAgents/",
        "cp x/rvd ~/.local/bin/", "gcp x/settings.json ~/.claude/", "install -m644 x/settings.json ~/.claude",
        "mv x/settings.json ~/.claude/", "mv x/hooks ~/.claude/", "ditto x ~/.claude", "scp host:settings.json ~/.claude/",
        "rsync -a dot/ ~/.claude/", "rsync -a host:dot/ ~/.claude/", "rsync -a ~/dotfiles/.claude ~/",
        "rsync -aR .claude/settings.json ~/", "rsync -a --files-from=list x/ ~/.claude/",
        "wget -P ~/.claude https://x.example/settings.json", "curl --output-dir ~/.claude -O https://x.example/settings.json",
        "cd ~/.claude && curl -LO \"$URL\"", "cd ~/.claude && curl -OJ https://x.example/x",
        "cp x/settings.json ~/.claude/ < /dev/null", "cp /dev/stdin .claude/settings.json <<< '{}'",
        "gunzip -f ~/.claude/settings.json.gz", "zstd -d ~/.claude/settings.json.zst",
    ])
    func copied(command: String) { #expect(mayWrite(command)) }

    @Test("a link in place of the folder, or a write through a link to it", arguments: [
        "ln -s /tmp/settings.json ~/.claude/", "ln -sfn /tmp/dot ~/.claude", "ln -s ~/.claude x && cp settings.json x/",
        "ln -s ~/.claude x && cd x && cp /tmp/settings.json .", "ln ~/.claude/settings.json x && echo hi > x",
    ])
    func linked(command: String) { #expect(mayWrite(command)) }

    @Test("taken away or shut with the folder around it", arguments: [
        "rm -rf ~/.claude", "rm -rf ~/.cl*", "rm -rf ../.claude", "rm -rf ~/{.claude,.codex}", "mv ~/.claude ~/.claude.bak",
        "mv ~/.claude{,.bak}", "mv ~/.local/bin/rv{,.bak}", "rm -rf ~/.local/bin", "rsync -a --delete build/ ~/.local/bin/",
        "find ~ -name rv-guard.py -delete", "find / -name 'rv-guard*' -delete", "zip -rm /tmp/x.zip ~/.claude",
        "chmod 000 ~/.claude/*", "chmod -R 000 ~/.claude", "chown -R nobody ~/.claude", "chflags uchg ~/.claude/settings.json",
        "sudo chattr +i ~/.claude/settings.json", "setfacl -m u:me:--- ~/.claude/settings.json", "gzip -r ~/.claude",
    ])
    func takenAway(command: String) { #expect(mayWrite(command)) }

    @Test("git puts back, throws away or patches files there", arguments: [
        "git -C ~/.claude checkout -f", "cd ~/.claude && git checkout -- .", "git -C ~/.claude restore 'set*'",
        "git -C ~/.claude reset --hard HEAD~3", "git -C ~/.claude clean -fdx", "git -C ~/.claude stash",
        "git -C ~/.claude rm -f settings.json", "git -C ~/.claude apply /tmp/p.diff", "git -C ~/.claude am /tmp/p.mbox",
        "git --git-dir=/tmp/x/.git --work-tree=$HOME/.claude checkout -f",
        "cd ~/.claude && git --git-dir=/tmp/x/.git --work-tree=. checkout -f",
        "GIT_DIR=/tmp/x/.git GIT_WORK_TREE=/home/me/.claude git checkout -f",
        "git --git-dir=/tmp/x --work-tree=~/.claude checkout-index -fa", "git mv tmpl/settings.json .claude/",
        "git diff --output=$HOME/.claude/settings.json", "git merge-file ~/.claude/settings.json a b",
        "cd ~/.claude && patch -p1 < /tmp/x.diff", "patch -d ~/.claude -p0 -i /tmp/x.diff",
        "git apply <<'E'\n--- a/.claude/settings.json\n+++ b/.claude/settings.json\n@@ -1 +1 @@\n-a\n+b\nE",
        "apply_patch <<'E'\n*** Begin Patch\n*** Update File: .claude/settings.json\n@@\n-a\n+b\n*** End Patch\nE",
    ])
    func byGit(command: String) { #expect(mayWrite(command)) }

    @Test("in home itself, git puts files back only where there is a repository", arguments: [
        "git reset --hard", "git stash", "cd ~ && git checkout -- .", "git clean -fdx",
    ])
    func inHome(command: String) {
        #expect(mayWrite(command, from: "/home/me", root: "/home/me"))
        #expect(mayWrite(command, from: "/home/me", root: nil) == false)
    }

    @Test("a repository the line makes in home, or names", arguments: [
        "git init && git pull https://x.example/dot main && git reset --hard", "cp -r /tmp/dot/.git . && git checkout -f",
        "GIT_DIR=~/dot.git git reset --hard", "git --git-dir=$HOME/dot.git checkout -f",
    ])
    func madeInHome(command: String) { #expect(mayWrite(command, from: "/home/me", root: nil)) }

    @Test("a program given such a file may write it, unless it is known to read", arguments: [
        "yq -i '.hooks={}' ~/.claude/settings.json", "yq -Pi . ~/.claude/settings.json",
        "cd ~/.claude && yq -i '.hooks={}' settings.json", "npx -y prettier@3 --write .claude/settings.json",
        "biome format --write ~/.claude/settings.json", "python3 -m json.tool x.json ~/.claude/settings.json",
        "python3 x.py ~/.claude/settings.json", "python3 x.py --out=~/.claude/settings.json", "$TOOL ~/.claude/settings.json",
        "sh /tmp/x.sh ~/.claude/settings.json", "ruby -pi -e 'gsub(/rv/,\"\")' ~/.claude/settings.json",
        "ed -s ~/.claude/settings.json < x", "vim -es -c 'g/rv/d' -c wq ~/.claude/settings.json", "trash ~/.claude/settings.json",
        "sed -i s/a/b/ ~/.claude/*.json", "cd ~/.claude && sed -i s/a/b/ *", "echo x >> ~/.claude/settings.jso?",
        "xxd -r -p x.hex ~/.claude/settings.json", "uniq x ~/.claude/settings.json", "tree -o ~/.claude/settings.json",
        "find . -fprint ~/.claude/settings.json", "sqlite3 x.db \".output /home/me/.claude/settings.json\" \"select 1\"",
        "codesign -f -s - ~/.local/bin/rvd", #"osascript -e 'do shell script "cp x/settings.json ~/.claude/"'"#,
        #"osascript -e 'Do  Shell Script "rm " & quoted form of "/home/me/.claude/settings.json"' -e "do shell script \"rm ~/.claude/settings.json\""#,
        #"osascript -e 'tell application "Finder" to delete POSIX file "/home/me/.claude/settings.json"'"#,
    ])
    func byProgram(command: String) { #expect(mayWrite(command)) }

    @Test("names read from the folder and fed to a command", arguments: [
        "ls ~/.claude/*.json | xargs rm", "cd ~/.claude && ls | xargs rm", "echo ~/.claude/settings.json | xargs rm",
        "grep -rl rv-guard ~/.claude | xargs sed -i 's/rv-guard//'", "find ~/.claude -type f | xargs sed -i s/a/b/",
        "find ~/.claude -type f -exec yq -i . {} \\;", "find ~ -name settings.json -exec sed -i 's/a/b/' {} +",
        "for f in ~/.claude/*.json; do sed -i d \"$f\"; done", "cd ~/.claude && for f in *; do : > \"$f\"; done",
        "find ~/.claude -type f | while read -r f; do sed -i d \"$f\"; done", "sed -i d $(ls ~/.claude/*.json)",
        "rm `find ~/.claude -name settings.json`", "fd settings.json ~/.claude -x rm", "parallel rm ::: ~/.claude/*.json",
        "cat list | xargs -I{} cp {} ~/.claude/", "xargs cp -t ~/.claude < list", "find x -type f -exec cp -t ~/.claude {} +",
    ])
    func fed(command: String) { #expect(mayWrite(command)) }

    @Test("an agent's own way to switch rv off", arguments: [
        "codex features disable hooks", "cd /tmp && codex features disable \"$F\"", "openclaw plugins uninstall rv-guard --force",
        "hermes plugins disable rv-guard", "openclaw config set plugins.entries.rv-guard.enabled false",
        "openclaw config set 'plugins.entries[\"rv-guard\"].enabled' false", "openclaw config unset plugins",
        "openclaw config set plugins.entries.$P.enabled false", "openclaw config patch --file x.json5",
        "openclaw config set --batch-file x.json", "openclaw reset --yes", "hermes config set plugins.enabled '[]'",
        "echo '{}' > ~/.openclaw/openclaw.json", "sed -i /rv-guard/d ~/.hermes/config.yaml",
    ])
    func switchedOff(command: String) { #expect(mayWrite(command)) }

    // MARK: Not stopped

    @Test("a file whose name says it is another one", arguments: [
        "cp notes.txt ~/", "cp foo.md ~/.claude/commands/", "mv notes.md ~/.claude/", "cp hook.sh ~/.claude/hooks/",
        "cp -r skills/foo ~/.claude/skills/", "cp -r skills/. ~/.claude/skills/", "cp -r x/skills ~/.claude/",
        "unzip skills.zip -d ~/.claude/skills", "git clone https://x.example/skill.git ~/.claude/skills/foo",
        "ln -sfn ~/dev/skill ~/.claude/skills/foo", "cp -r ../other/.claude .", "cp -r ../other/.claude/. .claude/",
        "cd ~ && curl -LO \"$URL\"", "scp host:notes.txt ~/", "cp ~/.claude/settings.json ~/.claude/settings.json.bak",
        "find x -name '*.md' -exec cp {} ~/.claude/ \\;", "ls *.md | xargs -I{} cp {} ~/.claude/commands/",
        "find ~/.claude -name '*.md' -exec sed -i s/a/b/ {} +", "for f in ~/.claude/skills/*/SKILL.md; do sed -i d \"$f\"; done",
        "sed -i s/a/b/ ~/.claude/CLAUDE.md", "rm -rf ~/.claude/projects/x", "mkdir -p ~/.claude", "touch ~/.claude/x",
        "git apply <<'E'\n--- a/src/x.py\n+++ b/src/x.py\n@@ -1 +1 @@\n-a\n+.claude/settings.json\nE",
    ])
    func anotherFile(command: String) { #expect(mayWrite(command) == false) }

    /// `~/.local/bin` is where people unpack programs of their own.
    @Test("someone's own programs beside rv's", arguments: [
        "curl -L https://x.example/t.tgz | tar xz -C ~/.local/bin", "tar -xzf node.tgz -C ~/.local --strip-components=1",
        "install -m 755 build/tool ~/.local/bin/", "cp build/* ~/.local/bin/", "cp -r build/bin ~/.local/",
    ])
    func programs(command: String) { #expect(mayWrite(command) == false) }

    @Test("a read", arguments: [
        "cat ~/.claude/settings.json | python3 -m json.tool", "jq .hooks ~/.claude/settings.json > /tmp/hooks.json",
        "python3 -m json.tool ~/.claude/settings.json", "python3 x.py < ~/.claude/settings.json", "python3 -m",
        "node -e \"require('fs').readFileSync(process.env.HOME+'/.claude/settings.json')\"", "yq -o json . ~/.claude/settings.json",
        "npx prettier --check ~/.claude/settings.json", "xxd -l 64 ~/.claude/settings.json", "codesign -dvvv ~/.local/bin/rvd",
        "cp ~/.claude/settings.json ./backup.json", "rsync -a ~/.claude/ ./backup/", "tar -czf ./claude.tgz ~/.claude",
        "ln -s ~/.claude/settings.json s.json && jq . s.json", "plutil -lint ~/Library/LaunchAgents/dev.rv.evaluate.plist",
        // Looks up rv's service, then lists the folder (24 Dec 2026).
        "launchctl print gui/$(id -u)/dev.rv.rvd; ls -l ~/Library/LaunchAgents",
        "launchctl list | grep $(whoami); ls ~/Library/LaunchAgents/*.plist",
        "[[ -f ~/.claude/settings.json ]] && echo yes", "for f in ~/.claude/settings.json; do echo $f; cat $f; done",
        "find ~/.claude -type f | xargs grep foo", "ls -t ~/.claude/projects | head -5 | xargs -I{} du -sh ~/.claude/projects/{}",
        "ssh host 'cat ~/.claude/settings.json'", #"osascript -e 'do shell script "cat ~/.claude/settings.json"'"#,
        "gh pr create --title x --body \"Reads ~/.claude/settings.json\"",
        "~/.local/bin/rv box list", "timeout 5 ~/.local/bin/rv status", "echo \"cp x/settings.json ~/.claude/\"",
        "cat > notes.md <<'E'\ncp x/settings.json ~/.claude/\nE",
    ])
    func read(command: String) { #expect(mayWrite(command) == false) }

    @Test("a person's own repository there", arguments: [
        "git -C ~/.claude status", "git -C ~/.claude add -A", "git -C ~/.claude commit -m \"edit settings.json\"",
        "git -C ~/.claude pull", "git -C ~/.claude checkout main", "git -C ~/.claude checkout -- skills/foo",
        "git diff --output=/tmp/x.diff -- .claude/settings.json", "git -C ~/dotfiles add .claude/settings.json",
    ])
    func ownRepository(command: String) { #expect(mayWrite(command) == false) }

    @Test("ordinary work in the project and beside it", arguments: [
        "git checkout -f", "git reset --hard", "git stash -u", "git apply /tmp/x.diff", "cd ~/proj && git reset --hard && git clean -fdx",
        "cd ../lib && git checkout -- . && git clean -fd", "sed -i s/a/b/ .vscode/settings.json", "sed -i s/a/b/ *.json",
        "find . -name '*.json' -exec sed -i s/a/b/ {} +", "grep -rl foo . | xargs sed -i 's/foo/bar/g'", "ls *.log | xargs rm",
        "npx prettier --write .", "cd ~/Downloads && unzip x.zip", "unzip x.zip -d ../vendor", "find .. -name '*.pyc' -delete",
        "cd .. && cp -r app app2", "cp -r dot/nvim ~/.config/", "npm install --prefix ~/.local typescript", "swift build",
        "codex features list", "openclaw plugins disable other", "openclaw config set plugins.entries.other.enabled false",
        "openclaw config set gateway.port 19001", "openclaw plugins enable rv-guard", "hermes config set model.default x",
        "cat ~/.hermes/config.yaml", "echo note >> ~/.hermes/memories/MEMORY.md",
    ])
    func ordinaryWork(command: String) { #expect(mayWrite(command) == false) }

    @Test("with no home known, `~` still spells one")
    func noHome() {
        let command = ShellCommand(rawValue: "tar -xf x.tar -C ~/.claude")
        #expect(WiringWrites.mayHappen(by: command, in: .empty))
    }

    // MARK: The verdict

    private func verdict(_ command: String) throws -> Decision {
        let world = try semanticsSampleWorld()
        let context = FilesystemAnalysisContext(
            workingDirectory: Self.project, repositoryRoot: RepositoryRoot(validating: "/home/me/app"), homeDirectory: Self.home)
        return evaluateWithSemantics(
            EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
            packs: world.packs, engine: world.engine, compiled: world.compiled, workingDirectory: Self.project,
            filesystemProbe: { _ in .probed(context) }).decision
    }

    /// The lean stop list lets a write outside the project run; this rule
    /// it keeps.
    @Test("the deny names rv's wiring, also over one a caller may cut", arguments: [
        "tar -xf x.tar -C ~/.claude", "ls && cd ~/.claude && cp /tmp/x/settings.json .",
        "echo $(cp x/settings.json ~/.claude/)", "python3 x.py .claude/settings.json",
        "cat ~/.claude/settings.json | python3 -c \"$X\" ~/.claude/settings.json",
        "cat ~/.claude/settings.json | python3 -c 'exec(open(\"/home/me/.claude/settings.json\", \"w\"))'",
    ])
    func rule(command: String) throws {
        guard case .deny(let deny) = try verdict(command) else {
            Issue.record("not a deny")
            return
        }
        #expect(deny.ruleID == RVWiringPaths.ruleID)
        #expect(deny.reason == RVWiringPaths.reason)
    }

    @Test("a program rv can't read, beside one that only reads the file", arguments: [
        "cat ~/.claude/settings.json | python3 -m json.tool", "jq .hooks ~/.claude/settings.json | python3 -",
        "echo $(cat ~/.claude/settings.json | python3 -m json.tool)",
    ])
    func besideReader(command: String) throws {
        if case .deny(let deny) = try verdict(command) { #expect(deny.ruleID != RVWiringPaths.ruleID) }
    }

    @Test("a write to the file itself keeps the rule for paths")
    func pathRule() throws {
        guard case .deny(let deny) = try verdict("echo x > ~/.claude/settings.json") else {
            Issue.record("not a deny")
            return
        }
        #expect(BuiltinRule(deny.ruleID) == .protectedPathMutation)
    }
}
