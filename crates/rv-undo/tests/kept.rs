//! What gets into a copy, what does not and what is said about it. The cases
//! are those of the Swift rv's `UndoLossTests`, `UndoOutsideTests` and
//! `UndoPathspecTests`.
#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use std::os::unix::fs::{PermissionsExt as _, symlink};
use std::path::{Path, PathBuf};
use std::time::Duration;

use common::World;
use rv_core::Host;
use rv_undo::{Budget, Copy, Keeper, Kind, Loss};

/// The kept paths from the home folder.
fn paths(world: &World, copy: &Copy) -> Vec<String> {
    let mut paths: Vec<String> = copy
        .files
        .iter()
        .filter(|f| f.kind != Kind::Nothing)
        .map(|f| f.was_at.strip_prefix(&world.home).unwrap_or(&f.was_at).display().to_string())
        .collect();
    paths.sort();
    paths
}

/// How many files, links and folders a copy holds, except empty entries.
fn entries(copy: &Copy) -> u64 {
    copy.files.iter().map(|f| f.entries).sum()
}

#[test]
fn a_deleted_file_a_folder_and_a_glob_come_back() {
    let world = World::empty();
    for file in
        ["notes.txt", "a.log", "b.log", ".hidden.log", "src/x/one.py", "src/two.py", "src/two.txt"]
    {
        world.write(file, file);
    }
    let command = "rm notes.txt *.log gone.txt; find src -name '*.py' -delete";
    let before = world.tree();
    let copy = world.does(command).unwrap();
    assert_eq!(
        paths(&world, &copy),
        [
            "project/a.log",
            "project/b.log",
            "project/notes.txt",
            "project/src/two.py",
            "project/src/x/one.py",
        ]
    );
    assert!(world.exists(".hidden.log") && copy.missing.is_empty());
    let back = world.undo(&copy);
    assert_eq!((back.files, back.left.len()), (5, 0));
    common::same(&world.tree(), &before, command);

    let copy = world.does("rm -rf src").unwrap();
    assert_eq!((paths(&world, &copy), entries(&copy)), (vec!["project/src".to_owned()], 5));
    assert_eq!((world.undo(&copy).files, world.tree() == before), (3, true));
}

#[test]
fn a_file_written_over_goes_back_and_the_agents_version_is_not_lost() {
    let world = World::empty();
    let notes = world.write("notes.txt", "mine\n");
    std::fs::set_permissions(&notes, std::fs::Permissions::from_mode(0o600)).unwrap();
    let copy = world.does("rm notes.txt; echo agent > notes.txt").unwrap();
    std::fs::set_permissions(&notes, std::fs::Permissions::from_mode(0o644)).unwrap();
    let back = world.undo(&copy);
    assert_eq!((back.files, world.read("notes.txt").as_str()), (1, "mine\n"));
    assert_eq!(notes.metadata().unwrap().permissions().mode() & 0o777, 0o600);
    // What the agent wrote is one more undo away.
    let copies = world.keeper.list().unwrap();
    assert_eq!(Some(&copies[0].id), back.replaced.as_ref());
    assert_eq!(copies[0].undoes.as_ref(), Some(&copy.id));
    assert!(copies[0].brings_back() && copies[1].put_back.is_some());
    world.keeper.put_back(&copies[0].id).unwrap();
    assert_eq!(world.read("notes.txt"), "agent\n");
    world.keeper.put_back(&copy.id).unwrap();

    // As it was already: nothing changes, and nothing is kept.
    let count = world.keeper.list().unwrap().len();
    let again = world.keeper.put_back(&copy.id).unwrap();
    assert!(!again.did_something() && again.replaced.is_none() && again.left.is_empty());
    assert_eq!(world.keeper.list().unwrap().len(), count);

    // A folder with something in it is not removed to make room.
    std::fs::remove_file(&notes).unwrap();
    world.write("notes.txt/x", "x");
    let back = world.keeper.put_back(&copy.id).unwrap();
    assert_eq!((back.files, back.left.len()), (0, 1), "{back:?}");
    assert!(back.left[0].starts_with("notes.txt was not put back"), "{back:?}");
    assert_eq!(world.read("notes.txt/x"), "x");
}

#[test]
fn an_archive_a_zip_and_a_patch_lose_only_what_they_name() {
    let world = World::empty();
    for file in [
        "src/a.txt",
        "src/deep/b.txt",
        "src/other.txt",
        "from/a.txt",
        "from/deep/b.txt",
        "from/new.txt",
    ] {
        world.write(file, if file.starts_with("src") { "mine\n" } else { "theirs, longer\n" });
    }
    world.run("tar -C from -czf t.tgz . && tar -czf top.tgz from && (cd from && zip -qr ../z.zip . || true)");
    world.run("diff -ru src from > p.diff || true");
    let before = world.tree();
    let mut commands = vec![
        "tar -xf t.tgz -C src",
        "tar xzf top.tgz --strip-components=1 -C src",
        "patch -d src -p1 < p.diff",
    ];
    if world.exists("z.zip") {
        commands.push("unzip -oq z.zip -d src");
    }
    for command in commands {
        let copy = world.does(command).unwrap_or_else(|| panic!("{command}: nothing kept"));
        assert_ne!(world.tree(), before, "{command}");
        assert_eq!(
            paths(&world, &copy),
            ["project/src/a.txt", "project/src/deep/b.txt"],
            "{command}"
        );
        world.undo(&copy);
        std::fs::remove_file(world.project.join("src/new.txt")).unwrap_or(());
        common::same(&world.tree(), &before, command);
    }
}

#[test]
fn a_new_file_an_empty_one_or_nothing_at_all_makes_no_copy() {
    let world = World::empty();
    world.write("empty.txt", "");
    world.write("a.txt", "a");
    world.write("docs/b.txt", "b");
    for command in [
        "rm gone",
        "rm *.log",
        "echo x > new.txt",
        "echo x > empty.txt",
        "cp a.txt docs",
        "cargo build",
    ] {
        assert_eq!(world.keep(command), None, "{command}");
    }
    let made = std::fs::read_dir(world.keeper.folder()).map_or(0, Iterator::count);
    assert_eq!(made, 0, "no folder is left behind");
}

#[test]
fn a_folder_loses_what_each_source_has_another_version_of() {
    let world = World::empty();
    for file in ["src/a.txt", "src/deep/b.txt", "src/new.txt", "c.txt"] {
        world.write(file, "newer\n");
    }
    for file in ["docs/a.txt", "docs/deep/b.txt", "docs/only.txt", "docs/c.txt", "docs/src/a.txt"] {
        world.write(file, "old\n");
    }
    // The same size and time as its source: a copy changes nothing.
    world.run("echo same > src/same.txt && cp -p src/same.txt docs/same.txt");
    let copy = world.keep("cp -r src/ c.txt docs").unwrap();
    assert_eq!(
        paths(&world, &copy),
        [
            "project/docs/a.txt",
            "project/docs/c.txt",
            "project/docs/deep/b.txt",
            "project/docs/src/a.txt",
        ]
    );
}

#[test]
fn a_mirrored_folder_gets_back_what_it_lost_and_keeps_what_is_new() {
    let world = World::empty();
    world.write("from/both.txt", "theirs, longer\n");
    world.write("to/both.txt", "mine\n");
    world.write("to/only.txt", "only mine\n");
    let copy = world.keep("rsync -a --delete from/ to/").unwrap();
    assert_eq!(paths(&world, &copy), ["project/to"]);
    world.write("to/both.txt", "theirs, longer\n");
    std::fs::remove_file(world.project.join("to/only.txt")).unwrap();
    world.write("to/new.txt", "new\n");
    assert_eq!(world.undo(&copy).files, 2);
    let texts = ["to/both.txt", "to/only.txt", "to/new.txt"].map(|name| world.read(name));
    assert_eq!(texts, ["mine\n", "only mine\n", "new\n"]);
}

#[test]
fn a_link_is_kept_and_so_is_the_file_a_write_through_it_reaches() {
    let world = World::empty();
    let real = world.write("real/notes.txt", "mine\n");
    let link = world.project.join("notes.txt");
    symlink("real/notes.txt", &link).unwrap();
    let before = world.tree();
    let copy = world.keep("ln -sf /dev/null notes.txt").unwrap();
    assert_eq!(paths(&world, &copy), ["project/notes.txt", "project/real/notes.txt"]);
    world.run("ln -sf /dev/null notes.txt");
    world.undo(&copy);
    common::same(&world.tree(), &before, "a replaced link");
    let copy = world.does("echo gone > notes.txt").unwrap();
    assert_eq!(std::fs::read_to_string(&real).unwrap(), "gone\n");
    world.undo(&copy);
    common::same(&world.tree(), &before, "a write through a link");
    // Deleting a link keeps the link, not what it leads to.
    let copy = world.does("rm notes.txt").unwrap();
    assert_eq!((paths(&world, &copy), copy.bytes), (vec!["project/notes.txt".to_owned()], 0));
}

#[test]
fn files_outside_the_project_are_kept_and_temporary_ones_are_not() {
    let world = World::empty();
    world.write("../Documents/tax.pdf", "tax\n");
    world.write("../Documents/old/x.txt", "x\n");
    world.write("a.txt", "a\n");
    let command = "rm -r a.txt ../Documents/old; cp a.txt ~/Documents/tax.pdf";
    let copy = world.keep_outside(command).unwrap();
    assert_eq!(paths(&world, &copy), ["Documents/old", "Documents/tax.pdf", "project/a.txt"]);

    let passing = tempfile::Builder::new().prefix("rv-undo").tempdir_in("/tmp").unwrap();
    std::fs::write(passing.path().join("out.txt"), "out").unwrap();
    let losses = vec![Loss::Paths(vec![passing.path().join("out.txt")])].into();
    let keeper = Keeper::at(world.home.join(".rv/undo"));
    // The agent works elsewhere.
    let elsewhere = keeper.clone().started_in(&world.project);
    assert_eq!(
        elsewhere.keep(&world.id(), Host::Claude, "x", &losses, Budget::default()).unwrap(),
        None
    );
    // The agent works there.
    let there = keeper.started_in(passing.path());
    let copy =
        there.keep(&world.id(), Host::Claude, "x", &losses, Budget::default()).unwrap().unwrap();
    assert_eq!((copy.files.len(), copy.project), (1, Some(passing.path().canonicalize().unwrap())));
}

/// Unlike a file that is deleted there, a change to one that Git has was made
/// by hand.
#[test]
fn what_git_throws_away_in_a_temporary_folder_is_kept() {
    let world = World::empty();
    let folder = tempfile::Builder::new().prefix("rv-undo").tempdir_in("/tmp").unwrap();
    let there = folder.path().canonicalize().unwrap();
    let at = there.display();
    world.run(&format!(
        "cd {at} && git init -q && echo one > a.txt && git add a.txt && \
         git -c user.name=a -c user.email=a@b.c commit -qm one && echo two > a.txt"
    ));
    let copy = world.does(&format!("cd {at} && git reset -q --hard")).unwrap();
    assert_eq!(std::fs::read_to_string(there.join("a.txt")).unwrap(), "one\n");
    world.undo(&copy);
    assert_eq!(std::fs::read_to_string(there.join("a.txt")).unwrap(), "two\n");
}

#[test]
fn a_folder_that_tools_fill_again_is_kept_when_it_is_small() {
    let world = World::empty();
    for file in ["web/node_modules/y.js", "web/app.js", "maps/target/keep.txt"] {
        world.write(file, "x\n");
    }
    let copy = world.keep("rm -rf web maps").unwrap();
    assert_eq!((entries(&copy), copy.missing.len()), (7, 0));

    for number in 0..13_000 {
        std::fs::write(world.project.join(format!("web/node_modules/{number}.js")), "").unwrap();
    }
    let copy = world.keep("rm -rf web/node_modules").unwrap();
    assert!(!copy.brings_back());
    assert_eq!(
        copy.missing,
        ["web/node_modules was not kept: it is large, and your tools make it again."]
    );
    let copy = world.does("rm -rf web").unwrap();
    assert_eq!((entries(&copy), copy.missing.len()), (2, 1));
    world.undo(&copy);
    assert!(world.exists("web/app.js") && !world.exists("web/node_modules"));
}

#[test]
fn a_file_with_keys_is_kept_only_when_it_goes() {
    let world = World::empty();
    world.write("app/.env", "KEY=1\n");
    world.write("app/main.py", "x\n");
    world.write("../.ssh/config", "Host *\n");
    // Something only changes them: the old value stays where it was, so rv
    // makes no second one.
    let copy = world
        .keep_outside("echo x > app/.env; sed -i s/1/2/ app/main.py; echo > ~/.ssh/config")
        .unwrap();
    assert_eq!(paths(&world, &copy), ["project/app/main.py"]);
    assert_eq!(copy.missing.len(), 1);
    assert!(
        copy.missing[0].starts_with("project/app/.env and one more were not kept: they hold keys"),
        "{copy:?}"
    );
    // They are deleted: the copy is all that is left.
    let copy = world.does("rm -rf app").unwrap();
    assert!(copy.missing.is_empty());
    // Nobody else gets at it. A folder that was copied in one go has the modes
    // it had, and lies in one that is shut to others.
    let files = world.keeper.folder().join(&copy.id).join("files");
    let mode = |path: &Path| path.metadata().unwrap().permissions().mode() & 0o777;
    assert_eq!(mode(&files), 0o700);
    for file in std::fs::read_dir(&files).unwrap().map(Result::unwrap) {
        assert!(file.path().is_dir() || mode(&file.path()) == 0o600, "{file:?}");
    }
    world.undo(&copy);
    assert_eq!(world.read("app/.env"), "KEY=1\n");
}

#[test]
fn rvs_own_folder_is_never_copied() {
    let world = World::empty();
    world.write("a.txt", "a\n");
    world.keep("rm a.txt").unwrap();
    assert_eq!(world.keep_outside("rm -rf ~/.rv"), None);
    let copy = world.keep_outside("rm -rf ~").unwrap();
    let list = std::fs::read_to_string(world.keeper.folder().join(&copy.id).join("contents.jsonl"))
        .unwrap();
    assert!(list.contains("project/a.txt") && !list.contains(".rv"), "{list}");
}

#[test]
fn everything_in_the_store_is_only_its_owners() {
    let world = World::empty();
    let open = world.write("open.txt", "x\n");
    std::fs::set_permissions(&open, std::fs::Permissions::from_mode(0o666)).unwrap();
    // A folder that somebody opened up is closed again.
    std::fs::create_dir_all(world.keeper.folder()).unwrap();
    std::fs::set_permissions(world.keeper.folder(), std::fs::Permissions::from_mode(0o755))
        .unwrap();
    let copy = world.keep("rm open.txt").unwrap();
    let mode = |path: &Path| path.metadata().unwrap().permissions().mode() & 0o777;
    assert_eq!(mode(world.keeper.folder()), 0o700);
    for (path, seen) in common::tree(world.keeper.folder(), &|_| true) {
        let mode = match seen {
            common::Seen::File { mode, .. } | common::Seen::Folder { mode } => mode,
            common::Seen::Link(_) => panic!("{path:?}"),
        };
        assert_eq!(mode & 0o077, 0, "{path:?}");
    }
    world.run("rm open.txt");
    world.undo(&copy);
    assert_eq!(mode(&open), 0o666);
}

#[test]
fn too_many_files_or_no_time_leaves_a_note_and_the_command_runs() {
    let world = World::empty();
    for number in 0..30 {
        world.write(format!("src/{number}.txt"), "x\n");
    }
    let some = Budget { entries: 10, ..Budget::default() };
    let copy = world.keep_in(&world.project, "rm -rf src", some).unwrap();
    assert!(entries(&copy) < 12, "{copy:?}");
    assert!(copy.missing[0].contains("rv keeps up to 10 files"), "{copy:?}");
    let none = Budget { time: Duration::ZERO, ..Budget::default() };
    let copy = world.keep_in(&world.project, "rm -rf src", none).unwrap();
    assert!(!copy.brings_back() && copy.missing[0].contains("took too long"), "{copy:?}");
}

/// Named files get all the time there is; what tools make again does not.
#[test]
fn what_tools_make_again_gets_little_time() {
    let world = World::empty();
    world.write("src/1.txt", "x\n");
    world.write("node_modules/x/index.js", "x\n");
    let budget = Budget { quick: Duration::ZERO, ..Budget::default() };
    let copy = world.keep_in(&world.project, "rm -rf node_modules src", budget).unwrap();
    assert_eq!(copy.files.iter().map(|file| file.entries).collect::<Vec<_>>(), [0, 2]);
    assert_eq!(
        copy.missing,
        ["node_modules was not kept: it is large, and your tools make it again."]
    );
    let in_case = world.keep_in(&world.project, "rm -rf \"$OUT\"", budget).unwrap();
    assert!(!in_case.brings_back(), "{in_case:?}");
}

#[test]
fn a_file_too_big_for_the_copy_costs_only_itself() {
    let world = World::empty();
    world.write("big.bin", vec![1; 8192]);
    world.write("notes.txt", "mine\n");
    let small = Budget { bytes: 5000, ..Budget::default() };
    let copy = world.keep_in(&world.project, "rm big.bin notes.txt", small).unwrap();
    if copy.missing.is_empty() {
        // This disk makes clones, which cost nothing.
        assert_eq!(paths(&world, &copy), ["project/big.bin", "project/notes.txt"]);
        return;
    }
    assert_eq!(paths(&world, &copy), ["project/notes.txt"]);
    assert_eq!(
        copy.missing,
        ["big.bin was not kept: too big (8 KB). rv keeps up to 4 KB before a command."]
    );
}

#[test]
fn a_record_that_was_changed_is_refused() {
    let world = World::empty();
    world.write("notes.txt", "mine\n");
    let copy = world.does("rm notes.txt").unwrap();
    let record = world.keeper.folder().join(&copy.id).join("copy.json");
    let list = world.keeper.folder().join(&copy.id).join("contents.jsonl");
    let (text, items) =
        (std::fs::read_to_string(&record).unwrap(), std::fs::read_to_string(&list).unwrap());
    let was_at = world.project.join("notes.txt").display().to_string();
    let own = world.keeper.folder().join("x").display().to_string();
    for odd in ["notes.txt", "/home/../etc/x", "/", "", own.as_str()] {
        std::fs::write(&record, text.replace(&was_at, odd)).unwrap();
        assert!(world.keeper.put_back(&copy.id).is_err(), "{odd}");
    }
    std::fs::write(&record, &text).unwrap();
    for (from, to) in
        [("\"of\":0", "\"of\":7"), ("\"of\":0", "\"of\":0,\"at\":\"../x\""), ("{", "")]
    {
        std::fs::write(&list, items.replacen(from, to, 1)).unwrap();
        assert!(world.keeper.put_back(&copy.id).is_err(), "{to}");
    }
    assert!(!world.exists("notes.txt"));
    std::fs::write(&list, &items).unwrap();
    assert_eq!(world.undo(&copy).files, 1);
}

#[test]
fn an_id_can_be_shortened_and_a_wrong_one_is_said_to_be_wrong() {
    let world = World::empty();
    world.write("notes.txt", "mine\n");
    let copy = world.does("rm notes.txt").unwrap();
    for wrong in ["", "nope", "../..", "/"] {
        assert_eq!(world.keeper.put_back(wrong).unwrap_err().exit_code(), 2, "{wrong}");
    }
    let end = &copy.id[copy.id.len() - 6..];
    assert_eq!(world.keeper.put_back(end).unwrap().files, 1);
}

// Files named to Git.

/// `main` holds `a.txt` and `Sources/x.swift`; on `other`, `x.swift` differs
/// and `new.swift` exists.
fn sources() -> World {
    let world = World::empty();
    world.run(
        "git init -q -b main . && echo one > a.txt && mkdir Sources && echo main > Sources/x.swift \
         && git add -A && git commit -qm first && git checkout -qb other && echo other > Sources/x.swift \
         && echo 'other new' > Sources/new.swift && git add -A && git commit -qm other && git checkout -q main",
    );
    world
}

#[test]
fn files_from_another_branch_come_back_even_after_a_commit() {
    let world = sources();
    world.write("Sources/x.swift", "main\nunsaved\n");
    let folder = world.project.join("Sources");
    let command = "git checkout other -- ../Sources";
    let copy = world.keep_in(&folder, command, Budget::default()).unwrap();
    assert!(world.try_run_in(&folder, command).status.success());
    assert_eq!(world.read("Sources/x.swift"), "other\n");
    world.run("git commit -qm 'took theirs'");
    let back = world.undo(&copy);
    assert_eq!(world.read("Sources/x.swift"), "main\nunsaved\n");
    assert!(!world.exists("Sources/new.swift"));
    // The commit stays, so what is staged stays too.
    assert_eq!(world.run("git log -1 --format=%s"), "took theirs\n", "{back:?}");
}

#[test]
fn an_unknown_file_that_a_branch_writes_over_comes_back() {
    let world = sources();
    world.write("Sources/new.swift", "my own new file\n");
    for command in
        ["git checkout other -- Sources", "git reset --hard other", "git checkout -f other"]
    {
        let copy = world.does(command).unwrap();
        assert_eq!(world.read("Sources/new.swift"), "other new\n", "{command}");
        let back = world.undo(&copy);
        assert_eq!(
            (world.read("Sources/new.swift").as_str(), back.left.len()),
            ("my own new file\n", 0),
            "{command}"
        );
        assert_eq!(world.run("git status --porcelain"), "?? Sources/new.swift\n", "{command}");
    }
    // From what is staged, an unknown file is never touched.
    assert_eq!(world.keep("git checkout -- Sources"), None);
}

#[test]
fn a_clean_file_and_a_branch_name_lose_nothing() {
    let world = sources();
    for command in [
        "git checkout -- a.txt",
        "git checkout other",
        "git checkout HEAD -- .",
        "git reset --hard",
        "git clean -fd",
    ] {
        assert_eq!(world.keep(command), None, "{command}");
    }
}

#[test]
fn a_file_in_the_place_of_a_folder_comes_back() {
    let world = sources();
    world.run("git checkout -q other && mkdir d && echo theirs > d/f && git add d && git commit -qm d && git checkout -q main");
    world.write("d", "my own file d\n");
    let before = world.tree();
    let copy = world.keep("git checkout -f other").unwrap();
    if world.try_run("git checkout -qf other").status.success() {
        world.undo(&copy);
    }
    common::same(&world.tree(), &before, "a file where a folder was");
}

#[test]
fn what_git_was_told_not_to_look_at_is_said() {
    let world = sources();
    world.run("git config submodule.recurse true");
    world.write("a.txt", "changed\n");
    let copy = world.keep("git reset --hard").unwrap();
    assert_eq!(copy.missing, ["Unsaved work in this project's submodules was not kept."]);
}

#[test]
fn a_folder_that_git_cannot_read_still_keeps_the_named_files() {
    let world = sources();
    world.write("a.txt", "changed\n");
    std::fs::write(world.project.join(".git/config"), "[core\n").unwrap();
    let copy = world.keep("git checkout -- a.txt").unwrap();
    assert_eq!(
        (paths(&world, &copy), copy.missing.len()),
        (vec!["project/a.txt".to_owned()], 1),
        "{copy:?}"
    );
}

#[test]
fn before_the_first_commit_staged_files_come_back() {
    let world = World::empty();
    world.run("git init -q -b main . && echo first > first.txt && git add first.txt");
    world.round_trip("git rm -qrf first.txt");
    world.round_trip("git clean -fdx; rm -rf first.txt");
}

#[test]
fn a_bare_project_loses_only_names() {
    let world = sources();
    world.run("git clone -q --bare . ../bare.git");
    let bare: PathBuf = world.home.join("bare.git");
    let copy = world.keep_in(&bare, "git branch -D other", Budget::default()).unwrap();
    assert_eq!((copy.files.len(), copy.references.len()), (0, 1));
    assert!(world.try_run_in(&bare, "git branch -D other").status.success());
    assert_eq!(world.undo(&copy).references, 1);
    assert_eq!(world.keep_in(&bare, "git reset --hard; git clean -fdx", Budget::default()), None);
}
