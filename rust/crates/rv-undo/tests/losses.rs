//! What a command would take away, read from its text. The rows are those of
//! the Swift rv's `CommandLossesTests`; a row that differs says why.
#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

use std::path::{Path, PathBuf};

use rv_undo::{Doubt, Folders, List, Loss, Losses, Target, Unknown, losses};

fn read(command: &str) -> Vec<Loss> {
    read_all(command).named
}

fn read_all(command: &str) -> Losses {
    let reading = rv_shell::read(command, &rv_shell::Limits::default());
    let start = Path::new("/repo");
    let known = Folders { start, home: Path::new("/home/me"), project: Some(start) };
    losses(&reading, &known)
}

/// Resolves `..` and a last `/`, as the disk will.
fn clean(path: &Path) -> String {
    let mut parts: Vec<&std::ffi::OsStr> = Vec::new();
    for part in path.components() {
        match part {
            std::path::Component::ParentDir => drop(parts.pop()),
            std::path::Component::Normal(name) => parts.push(name),
            _ => {}
        }
    }
    let path = PathBuf::from("/").join(parts.iter().collect::<PathBuf>());
    path.display().to_string()
}

fn deleted(command: &str) -> Vec<String> {
    let paths = read(command).into_iter().filter_map(|loss| match loss {
        Loss::Paths(paths) => Some(paths),
        Loss::Worktree(path) => Some(vec![path]),
        _ => None,
    });
    paths.flatten().map(|p| clean(&p)).collect()
}

fn written(command: &str) -> Vec<String> {
    let paths = read(command).into_iter().filter_map(|loss| match loss {
        Loss::Onto { at, .. } => Some(clean(&at)),
        _ => None,
    });
    paths.collect()
}

#[test]
fn deleted_files_are_named() {
    for (command, paths) in [
        ("rm notes.txt", &["/repo/notes.txt"][..]),
        ("rm -r src", &["/repo/src"]),
        ("rm -f a.txt b/c.txt", &["/repo/a.txt", "/repo/b/c.txt"]),
        ("rm *.txt", &["/repo/*.txt"]),
        ("unlink notes.txt", &["/repo/notes.txt"]),
        ("cd sub && rm x.txt", &["/repo/sub/x.txt"]),
        ("cd /tmp/a; cd b && rm -r c", &["/tmp/a/b/c"]),
        ("ls && rm -rf src; echo done", &["/repo/src"]),
        ("bash -c 'rm -r src && echo ok'", &["/repo/src"]),
        ("sudo rm ~/notes.txt", &["/home/me/notes.txt"]),
        ("rm \"$HOME/notes.txt\" $PWD/x", &["/home/me/notes.txt", "/repo/x"]),
        ("cd sub && rm \"$PWD/b.txt\"", &["/repo/sub/b.txt"]),
        ("cd sub && rm -r $(git rev-parse --show-toplevel)/src", &["/repo/src"]),
        ("cd \"$(git rev-parse --show-toplevel)\" && rm notes.txt", &["/repo/notes.txt"]),
        ("cd $HOME/x && rm notes.txt", &["/home/me/x/notes.txt"]),
        ("rsync -a --delete empty/ src/", &["/repo/src"]),
        ("tar --remove-files -cf a.tar src docs", &["/repo/src", "/repo/docs"]),
        ("rm \"my notes.txt\"", &["/repo/my notes.txt"]),
        ("rm my\\ notes.txt", &["/repo/my notes.txt"]),
        ("rm $'a\\nb'", &["/repo/a\nb"]),
        ("rm -- -rf", &["/repo/-rf"]),
        ("rm -f src/{main,util}.py", &["/repo/src/main.py", "/repo/src/util.py"]),
        ("git rm -rf src notes.txt", &["/repo/src", "/repo/notes.txt"]),
        ("git worktree remove --force wt", &["/repo/wt"]),
        ("git worktree remove -f wt", &["/repo/wt"]),
        ("git -C sub rm x.txt 2>/dev/null", &["/repo/sub/x.txt"]),
        ("npx rimraf dist old", &["/repo/dist", "/repo/old"]),
        ("npx -y rimraf@5 --glob dist", &["/repo/dist"]),
        ("cd web && ./node_modules/.bin/rimraf dist", &["/repo/web/dist"]),
        ("eval 'rm notes.txt'", &["/repo/notes.txt"]),
        ("cd sub && eval \"rm x.txt && ls\"", &["/repo/sub/x.txt"]),
        ("`rm notes.txt`", &["/repo/notes.txt"]),
        ("find src -name '*.pyc' -delete", &["/repo/src/**/*.pyc"]),
        ("find . -type f -name '*.log' -mtime +3 -exec rm -f {} +", &["/repo/**/*.log"]),
        ("sudo find . docs -name x.log -delete", &["/repo/**/x.log", "/repo/docs/**/x.log"]),
        ("find build -type d -delete", &["/repo/build"]),
        ("find . -name '*.log' -exec sh -c 'rm \"$1\"' _ {} \\;", &["/repo/**/*.log"]),
        (
            "find src -name '*.md' -exec bash -c 'for f; do rm -f \"$f\"; done' _ {} +",
            &["/repo/src/**/*.md"],
        ),
        ("find src -type f -exec sh -c 'rm {}' \\;", &["/repo/src"]),
        ("cd /tmp && rm -rf \"$OLDPWD/src\"", &["/repo/src"]),
        ("cd sub; cd ..; rm -r ~-/x", &["/repo/sub/x"]),
        ("IFS=, ; X=src,docs; rm -rf $X", &["/repo/src", "/repo/docs"]),
        ("X='src docs'; while IFS= read -r l; do rm -rf $X; done", &["/repo/src", "/repo/docs"]),
        ("python3 -c \"import shutil; shutil.move('src', '/tmp/x')\"", &["/repo/src"]),
        // Any of the two names, where the Swift rv keeps the whole folder.
        ("find . -name a.txt -o -name b.txt -delete", &["/repo/**/a.txt", "/repo/**/b.txt"]),
        ("find src -name '*.tmp' -exec rm {} \\; -exec echo {} \\;", &["/repo/src/**/*.tmp"]),
        // The Swift rv could not place these.
        ("ls *.log | xargs rm", &["/repo/*.log"]),
        ("find . -name '*.bak' | xargs rm -f", &["/repo/**/*.bak"]),
    ] {
        assert_eq!(deleted(command), paths, "{command}");
    }
}

#[test]
fn files_written_over_are_named() {
    for (command, paths) in [
        ("echo x > notes.txt", &["/repo/notes.txt"][..]),
        ("echo x >notes.txt 2>err.log", &["/repo/notes.txt", "/repo/err.log"]),
        ("cat /dev/null >| src/main.py", &["/repo/src/main.py"]),
        ("cat > f.txt <<'EOF'\nrm other.txt\nEOF", &["/repo/f.txt"]),
        ("cat > f.txt <<'EOF'\nrm other.txt\n$(rm more.txt)\nEOF", &["/repo/f.txt"]),
        ("cp new.txt notes.txt", &["/repo/notes.txt"]),
        ("mv new.txt notes.txt", &["/repo/notes.txt"]),
        ("mv new.txt notes.txt > log 2>&1", &["/repo/log", "/repo/notes.txt"]),
        ("install new.txt notes.txt", &["/repo/notes.txt"]),
        ("ln -sf /dev/null notes.txt", &["/repo/notes.txt"]),
        ("shuf -o notes.txt a.txt", &["/repo/notes.txt"]),
        ("dd if=/dev/zero of=notes.txt count=1", &["/repo/notes.txt"]),
        (
            "cd src && apply_patch <<'X'\n*** Update File: a.py\n*** Move to: b.py\nX",
            &["/repo/src/a.py", "/repo/src/b.py"],
        ),
        ("truncate -s 0 notes.txt", &["/repo/notes.txt"]),
        ("truncate --size=0 ./src/main.py", &["/repo/src/main.py"]),
        ("shred notes.txt", &["/repo/notes.txt"]),
        ("gshred -zu -n 1 notes.txt", &["/repo/notes.txt"]),
        // `d` could be a file too. When there is none, it costs one look.
        ("sed -i d notes.txt", &["/repo/d", "/repo/notes.txt"]),
        ("sed -i.bak -e d notes.txt", &["/repo/notes.txt"]),
        ("perl -i -pe 's/.*//' src/main.py", &["/repo/src/main.py"]),
        ("tee notes.txt < new.txt", &["/repo/notes.txt"]),
        ("python3 -c \"open('notes.txt','w').close()\"", &["/repo/notes.txt"]),
        ("awk 'BEGIN{printf \"\" > \"../Documents/tax.pdf\"}'", &["/Documents/tax.pdf"]),
        (
            "awk '{ print $1, \"a > b\" > \"out.txt\"; print > \"b.txt\" }' in.txt",
            &["/repo/out.txt", "/repo/b.txt"],
        ),
        ("git mv -f new.txt notes.txt", &["/repo/notes.txt"]),
        ("curl -sSo data.json https://example.com/x", &["/repo/data.json"]),
        ("curl -LO https://example.com/dist/a.tgz?x=1", &["/repo/a.tgz"]),
        ("sort -u notes.txt -o notes.txt", &["/repo/notes.txt"]),
        ("sort -k 2 --output=out.txt in.txt", &["/repo/out.txt"]),
        ("sort x.txt | sponge notes.txt", &["/repo/notes.txt"]),
        ("patch -R notes.txt < a.diff", &["/repo/notes.txt"]),
        ("patch -d sub -o out.txt x.txt a.diff", &["/repo/sub/out.txt"]),
        ("sqlite3 app.db 'DROP TABLE users'", &["/repo/app.db", "/repo/app.db-wal"]),
        ("cp \"$X\" src/", &["/repo/src"]),
        ("cp --parents a/b.txt sub", &["/repo/sub/a/b.txt"]),
        ("rsync -aR a/b.txt sub", &["/repo/sub/a/b.txt"]),
        ("rsync -a host:/x/ src", &["/repo/src"]),
        ("scp -r host:x sub", &["/repo/sub"]),
    ] {
        assert_eq!(written(command), paths, "{command}");
    }
    assert_eq!(deleted("apply_patch <<'X'\n*** Delete File: ~/c.txt\nX"), ["/home/me/c.txt"]);
    let sed = written("find src -name '*.py' -exec sed -i s/a/b/ {} +");
    assert!(sed.contains(&"/repo/src/**/*.py".to_owned()), "{sed:?}");
}

#[test]
fn what_keeps_its_content_is_no_loss() {
    for command in [
        "ls -la",
        "git status",
        "cat notes.txt",
        "echo x >> notes.txt",
        "echo x >>notes.txt 2>>err.log",
        "echo x | tee -a notes.txt",
        "tee --append notes.txt < x",
        "touch notes.txt",
        "mkdir -p src",
        "chmod +x run.sh",
        "swift build 2>&1 | tail -5",
        "grep -r foo src",
        "echo 'rm notes.txt'",
        "git commit -m 'rm notes.txt > x'",
        "awk '{ print >> \"log.txt\" }' in.txt",
        "awk '{ print > \"/dev/stderr\" }' in.txt",
        "awk '{ print ($1 > \"b\") }' in.txt",
        "npm install rimraf",
        "git rm --cached notes.txt",
        "git rm -n notes.txt",
        "git add notes.txt",
        "git mv --dry-run a b",
        "git worktree remove wt",
        "git worktree add -f wt",
        "find . -name '*.md' -exec grep -l foo {} +",
        "ls | xargs -n1 basename",
        "ls | xargs mkdir -p",
        "rsync -a src/ host:/backup",
        "$TOOL notes.txt",
        "install -d build/out",
        "tar -tf y.tar",
        "echo '`rm notes.txt`'",
        "curl -sSL https://example.com/i.sh | sh",
        "wget https://example.com/a.tgz",
        "rm -rf $TMPDIR/y",
        "sort -k 2 -t o notes.txt",
        "sort x | sponge -a notes.txt",
        "patch --dry-run -p1 < a.diff",
        "git apply --check a.diff",
        "sqlite3 app.db 'select * from users'",
        "sqlite3 app.db .dump",
        "git --git-dir=/x/.git reset --hard",
        "git merge main",
        "git reset HEAD~1",
        "git reset --soft HEAD~1",
        "git clean -nd",
        "git stash",
        "git branch -d",
        "git tag v1",
        "cargo test > /dev/null",
        "ssh host 'rm -rf src'",
        "docker exec app rm -rf src",
        "rm -rf . ..",
        "git commit --amend -m x",
        "git push --force",
        // A target rv cannot name: there is nothing to copy.
        "rm \"$X\"",
        "echo x > \"$OUT\"",
        "cd \"$D\" && rm notes.txt",
        "mv a.txt \"$DEST\"",
        "while read f; do rm \"$f\"; done < list",
        "cd \"$D\" && git reset --hard",
    ] {
        assert_eq!(read(command), [], "{command}");
    }
}

#[test]
fn a_folder_takes_each_source_under_its_own_name() {
    for (command, sources, moves) in [
        ("cp a.txt b.txt docs", &["/repo/a.txt", "/repo/b.txt"][..], false),
        ("cp -t docs a.txt b.txt", &["/repo/a.txt", "/repo/b.txt"], false),
        ("cp -r src/ docs", &["/repo/src/"], false),
        ("cp -r src/. docs", &["/repo/src/./"], false),
        ("cp a.txt docs < /dev/null", &["/repo/a.txt"], false),
        ("mv a.txt b.txt docs", &["/repo/a.txt", "/repo/b.txt"], true),
        ("install a.txt docs", &["/repo/a.txt"], false),
        ("ln -sf ../a.txt docs", &["/repo/../a.txt"], false),
        ("rsync -a src/ docs", &["/repo/src/"], false),
        ("ditto src docs", &["/repo/src/"], false),
        ("find src -name '*.md' -exec mv {} docs \\;", &["/repo/src/**/*.md"], true),
    ] {
        let from: Vec<PathBuf> = sources.iter().map(PathBuf::from).collect();
        let found = read(command);
        let [Loss::Onto { at, from: got, moves: does }] = found.as_slice() else {
            panic!("{command}: {found:?}");
        };
        assert_eq!((clean(at).as_str(), *does), ("/repo/docs", moves), "{command}");
        let text =
            |paths: &[PathBuf]| paths.iter().map(|p| p.display().to_string()).collect::<Vec<_>>();
        assert_eq!(text(got), text(&from), "{command}");
    }
}

#[test]
fn a_list_of_files_is_read_later() {
    for (command, list, kind, into) in [
        ("tar -xf y.tar", "/repo/y.tar", List::Tar, "/repo"),
        ("tar xzf y.tgz -C out", "/repo/y.tgz", List::Tar, "/repo/out"),
        ("cd sub && tar xf y.tar", "/repo/sub/y.tar", List::Tar, "/repo/sub"),
        ("unzip -o -q x.zip -d out", "/repo/x.zip", List::Zip, "/repo/out"),
        ("patch -p1 < a.diff", "/repo/a.diff", List::Patch, "/repo"),
        ("cd sub && patch -p0 -i ../a.diff", "/repo/a.diff", List::Patch, "/repo/sub"),
        ("patch -p1 -i a.diff -d sub", "/repo/a.diff", List::Patch, "/repo/sub"),
        ("git apply -R --3way a.diff", "/repo/a.diff", List::Patch, "/repo"),
    ] {
        let found = read(command);
        let [Loss::Listed { list: from, kind: what, into: to }] = found.as_slice() else {
            panic!("{command}: {found:?}");
        };
        assert_eq!(
            (clean(from).as_str(), *what, clean(to).as_str()),
            (list, kind, into),
            "{command}"
        );
    }
}

#[test]
fn work_that_git_throws_away_is_found() {
    for (command, folder, to) in [
        ("git reset --hard", "/repo", Target::Head),
        ("git reset --hard && ls", "/repo", Target::Head),
        ("git reset --hard origin/main", "/repo", Target::Revision("origin/main".into())),
        ("git reset --hard \"$BASE\"", "/repo", Target::Unclear),
        ("git checkout-index -f -a", "/repo", Target::Staged),
        ("git read-tree -u --reset HEAD", "/repo", Target::Head),
        ("git merge --abort", "/repo", Target::Start),
        ("git rebase --skip", "/repo", Target::Unclear),
        ("git checkout -f \"$B\"", "/repo", Target::Unclear),
        ("git switch --discard-changes main", "/repo", Target::Revision("main".into())),
        ("git -C ../other reset --hard > /dev/null", "/other", Target::Head),
    ] {
        let found = read(command);
        let [Loss::Uncommitted { within, only: None, to: got }] = found.as_slice() else {
            panic!("{command}: {found:?}");
        };
        assert_eq!((clean(within).as_str(), got), (folder, &to), "{command}");
    }
    for (command, folder, names, to) in [
        ("cd sub; git checkout -- .", "/repo/sub", &["."][..], Target::Staged),
        ("git checkout a.txt", "/repo", &["a.txt"], Target::Staged),
        ("git checkout other -- src", "/repo", &["src"], Target::Revision("other".into())),
        ("git restore a.txt b.txt", "/repo", &["a.txt", "b.txt"], Target::Staged),
        ("git restore \"$PWD/a.txt\"", "/repo", &["/repo/a.txt"], Target::Staged),
        ("git restore -s HEAD~2 .", "/repo", &["."], Target::Revision("HEAD~2".into())),
    ] {
        let found = read(command);
        let [Loss::Uncommitted { within, only: Some(only), to: got }] = found.as_slice() else {
            panic!("{command}: {found:?}");
        };
        assert_eq!((clean(within).as_str(), got), (folder, &to), "{command}");
        assert_eq!(only, names, "{command}");
    }
    for (command, which, folders, projects) in [
        ("git clean -f", Unknown::NotIgnored, false, false),
        ("git clean -fdx", Unknown::All, true, false),
        ("git clean -ffdX", Unknown::Ignored, true, true),
    ] {
        let found = read(command);
        let [Loss::Unknown { which: a, folders: b, projects: c, .. }] = found.as_slice() else {
            panic!("{command}: {found:?}");
        };
        assert_eq!((*a, *b, *c), (which, folders, projects), "{command}");
    }
}

#[test]
fn names_that_git_forgets_are_found() {
    for (command, names) in [
        ("git branch -D feature", &["refs/heads/feature"][..]),
        ("git branch -d a b", &["refs/heads/a", "refs/heads/b"]),
        ("git branch -f main HEAD~3", &["refs/heads/main"]),
        ("git branch -rd origin/x", &["refs/remotes/origin/x"]),
        ("git checkout -B main other", &["refs/heads/main"]),
        ("git tag -d v1 v2", &["refs/tags/v1", "refs/tags/v2"]),
        ("git stash drop", &["stash@{0}"]),
        ("git stash drop stash@{2}", &["stash@{2}"]),
        ("git stash drop 1", &["stash@{1}"]),
        ("git stash clear", &["stash"]),
        ("git update-ref -d refs/heads/x", &["refs/heads/x"]),
    ] {
        let found = read(command);
        let got: Vec<&String> = found
            .iter()
            .filter_map(
                |loss| if let Loss::References { names, .. } = loss { Some(names) } else { None },
            )
            .flatten()
            .collect();
        assert_eq!(got, names, "{command}: {found:?}");
    }
}

#[test]
fn a_delete_without_a_name_is_told() {
    for command in [
        r#"rm -rf "$OUT""#,
        r#"rm -rf build "$OUT/x""#,
        r#"rm -rf "build/$ARCH""#,
        "rm -rf $(cat list)",
        "cat list | xargs rm -rf",
        "xargs rm -f < list",
        "fd -e log | xargs rm",
        "fd -e log -x rm",
        r#"find "$OUT" -name '*.o' -delete"#,
        r#"find "$OUT" -type f -exec rm {} +"#,
        r#"cd "$OUT" && rm -rf dist"#,
        r#"cd "$OUT" && find . -name '*.o' -delete"#,
        r#"while read f; do rm "$f"; done < list"#,
        r#"for p in $(ls packages); do rm -rf "packages/$p/dist"; done"#,
        r#"while read f; do : > "$f"; done < list"#,
        r#"for f in $(cat list); do mv "$f" /dev/null; done"#,
        "python3 -c 'import os; os.remove(name.strip())'",
        "node -e 'fs.rmSync(folder, {recursive: true})'",
        "perl -e 'unlink <src/*.txt>'",
        "ruby -e 'FileUtils.rm_rf(old)'",
    ] {
        assert!(read_all(command).has_unnamed(), "{command}");
    }
    for command in [
        "rm -rf build",
        r#"D=build; rm -rf "$D""#,
        r#"sh -c 'rm -rf "$1"' _ x"#,
        r#"D=$(mktemp -d); rm -rf "$D""#,
        r#"rm -rf "$TMPDIR/$X" "/tmp/build-$USER""#,
        r#"rm -rf "$HOME/x" ~/y"#,
        "rm -rf ./*",
        "ls *.log | xargs rm",
        "echo a b | xargs rm",
        "find . -name '*.orig' -print0 | xargs -0 rm -f",
        "find . -name '*.orig' -delete",
        "find . -type d -empty -delete",
        "find build -type f -exec rm {} +",
        "for f in *.txt; do rm \"$f\"; done",
        r#"cat "$OUT""#,
        r#"find "$OUT" -name '*.o'"#,
        r#"find "$OUT" -name '*.o' -exec cat {} +"#,
        "rm",
        "git rm --cached a",
        r#"make test > "$LOG""#,
        "make test clean-room=1",
        "python3 -c 'import shutil; shutil.rmtree(\"build\")'",
        "python3 -c 'd = tempfile.mkdtemp(); shutil.rmtree(d)'",
        "node -e 'fs.rmSync(path.join(os.tmpdir(), \"x\"))'",
    ] {
        assert!(!read_all(command).has_unnamed(), "{command}");
    }
}

#[test]
fn a_doubt_says_where_to_look() {
    let of = |command: &str| {
        let found = read_all(command);
        let names = |paths: Vec<PathBuf>| paths.iter().map(|p| clean(p)).collect::<Vec<_>>();
        (found.doubt, names(found.within), names(found.near))
    };
    let here = || vec!["/repo".to_owned()];
    for (command, doubt, within, near) in [
        ("rm -rf build", Doubt::None, vec![], vec![]),
        ("make clean", Doubt::Perhaps, here(), vec![]),
        ("just reset-db", Doubt::Perhaps, here(), vec![]),
        ("make test", Doubt::None, vec![], vec![]),
        // A program that rv cannot read.
        ("cat clean.sh | bash", Doubt::Perhaps, here(), vec![]),
        ("bash < clean.sh", Doubt::Perhaps, here(), vec![]),
        ("bash -c \"$(cat clean.sh)\"", Doubt::Perhaps, here(), vec![]),
        ("$TOOL src", Doubt::Perhaps, here(), vec![]),
        ("echo 'broken", Doubt::None, vec![], vec![]),
        (
            "python3 -c \"for p in Path('data').iterdir(): p.unlink()\"",
            Doubt::Folders,
            here(),
            vec![],
        ),
        ("python3 -c \"p.unlink()\"", Doubt::Files, here(), vec![]),
        ("rm \"$F\"", Doubt::Files, here(), vec![]),
        ("cd ../other && rm -rf \"$D\"", Doubt::Folders, vec!["/other".to_owned()], vec![]),
        (
            "rm $(find ~/Documents -name '*.old')",
            Doubt::Files,
            here(),
            vec!["/home/me/Documents".to_owned()],
        ),
        (
            "python3 -c \"shutil.rmtree(os.path.join(os.path.expanduser('~'), 'Documents'))\"",
            Doubt::Folders,
            here(),
            vec!["/home/me".to_owned(), "/home/me/Documents".to_owned()],
        ),
    ] {
        assert_eq!(of(command), (doubt, within, near), "{command}");
    }
}

/// What goes to a folder for temporary files does not stay there.
#[test]
fn a_move_out_of_reach_is_a_delete() {
    let deleted = |command: &str| {
        let named = read_all(command).named.into_iter();
        let paths = named.filter_map(|loss| match loss {
            Loss::Paths(paths) => Some(paths),
            _ => None,
        });
        paths.flatten().map(|path| clean(&path)).collect::<Vec<_>>()
    };
    for command in [
        "mv src /tmp/x && rm -rf /tmp/x",
        "mv src /tmp",
        "mv -t /private/tmp src",
        "mv src $TMPDIR/x",
        "D=$(mktemp -d); mv src \"$D\"",
        "mv src /dev/null",
    ] {
        assert!(deleted(command).contains(&"/repo/src".to_owned()), "{command}");
    }
    for command in ["mv src lib", "mv src ../tmp", "mv src /tmpfiles", "cp -r src /tmp/x"] {
        assert_eq!(deleted(command), [""; 0], "{command}");
    }
}

#[test]
fn python_and_perl_say_a_home_folder() {
    for (command, name) in [
        ("python3 -c \"shutil.rmtree(os.path.expanduser('~/x'))\"", "/home/me/x"),
        ("python3 -c \"shutil.rmtree(Path('x'))\"", "/repo/x"),
        ("perl -e 'unlink glob(\"$ENV{HOME}/x/*.txt\")'", "/home/me/x/*.txt"),
        ("perl -e 'use File::Path; rmtree(\"/data/x\")'", "/data/x"),
        ("perl -e 'unlink \"x\"'", "/repo/x"),
        ("mv x /dev/null", "/repo/x"),
    ] {
        assert_eq!(deleted(command), [name], "{command}");
    }
}
