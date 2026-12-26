import Testing
@testable import RVEngine

@Suite("A command that only names a program")
struct ProgramMentionTests {
    @Test("a search, a file reader or git reads the name", arguments: [
        "rg lvremove", "rg lvremove src", "grep -rn lvremove .", "rg -n 'lvremove|vgremove' src",
        "which lvremove", "type lvremove", "echo lvremove", "cat docs/lvremove.md", "ls -la lvremove.d",
        "git checkout -b fix/lvremove", "git switch -c fix/lvremove", "git commit -m lvremove",
        "git log -S lvremove", "git grep -n lvremove", "git add docs/lvremove.md",
        "git push -u origin fix/lvremove",
        "cd src && rg lvremove", "rg lvremove | head -5", "rg lvremove 2>/dev/null", "rg lvremove src 2>&1 | wc -l",
        "rg lvremove; swift build", "bash -c 'rg lvremove'", "rg lvremove > hits.txt", "rg lvremove > /tmp/hits.txt", "rg lvremove | sort -u",
        "rg lvremove > ~/notes/hits.txt", "rg lvremove > out/hits.txt", "history | grep lvremove", "man 8 lvremove | head -50",
        "journalctl -u lvm2-monitor | grep -i lvremove",
        "git fetch origin fix/lvremove", "git merge --no-ff fix/lvremove", "git push origin HEAD:fix/lvremove",
        "git push origin --delete fix/lvremove", "git cherry-pick fix/lvremove",
        "mv lvremove.md docs/ && git commit -m 'move lvremove docs'",
        "git worktree add ../x fix/lvremove", "gh issue list --search lvremove", "mkdir -p tests/lvremove",
        // The name goes on, so it is another word, whatever reads it.
        "vim docs/lvremove.md", "python3 lvremove.py", "sh lvremove-dry-run.sh", "cat > lvremove.md <<'EOF'\nhello\nEOF",
        "sed -n 1,5p lvremove.md | $PAGER",
        "rg lvremove # don't", "git commit -m 'fix #12: lvremove'", "rg 'a#b' lvremove\nls",
    ])
    func names(command: String) {
        #expect(onlyNamesProgram("lvremove", in: command))
    }

    @Test("the program runs, or rv cannot tell", arguments: [
        "lvremove -f vg0/data", "sudo lvremove vg0/data", "/sbin/lvremove vg0/data", "sbin/lvremove vg0/data",
        "command lvremove vg0/data", "command -p lvremove vg0/data",
        "env lvremove vg0/data", "nohup lvremove vg0/data", "timeout 5 lvremove vg0/data",
        "echo vg0/data | xargs lvremove", "xargs lvremove < volumes", "ssh host lvremove vg0/data",
        "find /dev/vg0 -exec lvremove {} +", "watch lvremove vg0/data", "bash -c 'lvremove vg0/data'",
        "rg lvremove && lvremove vg0/data", "rg lvremove; lv\\remove vg0/data", "rg lvremove; lv\"\"remove vg0/data",
        "rg lvremove\nlvremove vg0/data", "(rg lvremove; lvremove vg0/data)", "rg lvremove & lvremove vg0/data",
        // The name comes from, or its text goes to, somewhere that may run it.
        "$(which lvremove) vg0/data", "`which lvremove` vg0/data", "X=lvremove; $X vg0/data",
        "X=lvremove rg lvremove", "GIT_PAGER='lvremove vg0/data' git log -S lvremove",
        "grep lvremove teardown.sh | sh", "grep -h lvremove teardown.sh | sudo bash",
        "which lvremove | xargs -I{} {} vg0/data", "grep lvremove teardown.sh > run.sh; sh run.sh",
        "sh <(grep lvremove teardown.sh)", "eval \"$(grep lvremove teardown.sh)\"",
        "cat <<EOF | sh\nlvremove vg0/data\nEOF",
        "rg lvremove > ~/bin/ls; ls", "echo 'lvremove -f vg0/x' > .git/hooks/pre-commit; git commit -m x",
        "echo lvremove > /tmp/../bin/ls", "rg lvremove > ~/.local/bin/ls; ls", "rg lvremove > /etc/cron.d/x",
        "rg lvremove > hooks/pre-commit; git commit -m x",
        // A copy gives the program a name of its own.
        "cp /sbin/lvremove x; ./x -f vg0/root", "cp /usr/sbin/lvremove /tmp/lv && sudo /tmp/lv -f vg0/root",
        "mv lvremove x; ./x vg0/root", "ln -s /sbin/lvremove x; ./x vg0/root", "cat /sbin/lvremove > x; ./x vg0/root",
        "sort -o x /sbin/lvremove; ./x vg0/root", "git mv lvremove x; ./x vg0/root",
        // A flag or a remote that names a program to run.
        "man -P lvremove x", "rg --pre lvremove x vg0", "rg --pre=lvremove x vg0", "git grep --open-files-in-pager=lvremove x",
        "git grep -Olvremove x", "git push --receive-pack=lvremove host main", "git push --exec=lvremove host main",
        "git push ext::lvremove main", "git -c core.pager=lvremove log", "git rebase --exec lvremove main",
        "git bisect run lvremove vg0/data", "git config alias.x '!lvremove vg0/data'",
        "./rg lvremove vg0/data", "PATH=/tmp/bin rg lvremove",
        // Not in the table, whatever it does with the word.
        "python3 -m lvremove", "vim lvremove", "make lvremove", "git fetch --upload-pack=lvremove host",
        "git merge -s lvremove main", "sort --compress-program=lvremove x", "rg lvremove > x.sh; sh x.sh",
        // The quote in a comment reads as an open string.
        "bash -c \"echo a # don't\nlvremove vg0/data\"", "bash -c '# it'\\''s old\nrg lvremove'", "bash -c 'ls;# x \\\nlvremove vg0/data'",
        "bash -c \"ls # it's\r\nlvremove vg0/data\"", "bash -c \"ls # it's \u{2028}\nlvremove vg0/data\"", "bash -c \"ls #\u{301} it's\nlvremove vg0/data\"",
        "lv\"\"remove vg0/data lvremove.md", "$(which lvremove) lvremove.md", "echo lvremove.md; lvremove vg0/data", "lvs",
    ])
    func mayRun(command: String) {
        #expect(onlyNamesProgram("lvremove", in: command) == false)
    }

    // MARK: Messages

    private static let body = "$(cat <<'EOF'\nfix: zfs destroy pool/x stops\n\nMore.\nEOF\n)"

    @Test("a commit or pull request message in a heredoc is one word", arguments: [
        ("git commit -m \"\(body)\"", "git commit -m message"),
        ("git reset --hard; git add -A && git commit -m \"\(body)\" && git push 2>&1 | tail -3",
         "git reset --hard; git add -A && git commit -m message && git push 2>&1 | tail -3"),
        ("gh pr create --title x --body \"\(body)\"", "gh pr create --title x --body message"),
        ("cat > n.md <<'EOF'\nhi\nEOF\ngit commit -m \"\(body)\"", "cat > n.md <<'EOF'\nhi\nEOF\ngit commit -m message"),
        ("command -v lvremove >/dev/null", "which lvremove >/dev/null"),
        ("cd x && command -V lvremove", "cd x && which lvremove"),
    ])
    func messageIsText(command: String, read: String) {
        #expect(withoutMessageText(command) == read)
    }

    @Test("a message something may read back, or that expands, stays in sight", arguments: [
        "git commit -m \"\(body)\"; git log -1 --format=%B | sh", "git commit -m \"\(body)\"; eval \"$(git log -1 --format=%B)\"",
        "git commit -m \"\(body)\"; git log -1 --format=%B > .git/hooks/post-commit", "sh -c \"\(body)\"", "eval \"\(body)\"",
        "git -c core.pager=\"\(body)\" log", "git -c alias.x=\"\(body)\" x", "git config alias.x \"\(body)\"",
        "git rebase --exec \"\(body)\" main", "git() { sh -c \"$3\"; }; git commit -m \"\(body)\"",
        "PATH=/tmp/bin git commit -m \"\(body)\"", "GIT_EDITOR=\"\(body)\" git commit", "./git commit -m \"\(body)\"",
        "git commit -m \"$(cat <<EOF\n$(zfs destroy pool/x)\nEOF\n)\"", "git commit -m \"$(sh <<'EOF'\nzfs destroy pool/x\nEOF\n)\"",
        "git commit -m \"$(cat <<'EOF' | sh\nzfs destroy pool/x\nEOF\n)\"", "git commit -m \"$(cat x <<'EOF' > y\nzfs destroy pool/x\nEOF\n)\"",
        "command lvremove -f vg0/x",
        // Its place is the whole outer body, which ends where that one does.
        "cat <<-OUT\n\tx $(git commit -m \"\(body)\")\n\tOUT",
    ])
    func messageThatMayRun(command: String) {
        #expect(withoutMessageText(command) == command)
    }

    // MARK: Comments

    @Test("a comment goes, with the quote in it", arguments: [
        ("lvremove -f vg0/x # don't", "lvremove -f vg0/x "),
        ("echo a # it's\nlvremove -f vg0/x # don't", "echo a \nlvremove -f vg0/x "),
        ("(echo a # it's\n)", "(echo a \n)"),
        ("echo $(date # it's\n) # don't", "echo $(date \n) "),
        ("echo `date # it's`; lvs", "echo `date `; lvs"),
    ])
    func commentGoes(command: String, read: String) {
        #expect(withoutComments(command) == read)
    }

    @Test("text that is no comment, or has no place of its own, stays", arguments: [
        "lvremove -f vg0/x", "echo '# x'; lvremove -f vg0/x", "echo a#b", "echo \"#1\"", "echo ${#x}",
        "cat <<EOF\n# lvremove\nEOF",
        // Its place is the whole substitution, or the whole body.
        "echo `lvremove -f vg0/x; echo \\$x # it's` > log",
        "cat <<-EOF\n# $(lvremove -f vg0/x # now\n\t)\n\tEOF",
        // zsh ends the group at the first `}`, bash at the second.
        "{ echo a } # don't\nlvremove -f vg0/x\n}",
    ])
    func noCommentStays(command: String) {
        #expect(withoutComments(command) == command)
    }
}
