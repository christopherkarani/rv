//! Odd names, odd files, odd projects and projects that mean harm.
#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use std::ffi::OsStr;
use std::os::unix::ffi::OsStrExt as _;
use std::os::unix::fs::{FileExt as _, MetadataExt as _, PermissionsExt as _, symlink};
use std::path::Path;
use std::process::Command;
use std::time::{Duration, Instant};

use common::World;
use rv_core::Host;
use rv_undo::{Budget, Loss};

#[test]
fn any_name_comes_back() {
    let world = World::empty();
    let names: [&[u8]; 9] = [
        b"with space",
        b"line\nbreak",
        b"tab\t\"quote\" 'x'",
        common::ODD,
        b"-rf",
        b"*",
        b"[id].tsx",
        "ä-n\u{308}".as_bytes(),
        b"\\back",
    ];
    for name in names {
        world.write(OsStr::from_bytes(name), name);
        world.write(Path::new("deep").join(OsStr::from_bytes(name)).join("x"), "x");
    }
    let before = world.tree();
    let copy = world.does("rm -rf -- *").unwrap();
    assert!(world.tree().is_empty() && copy.missing.is_empty());
    assert!(world.undo(&copy).left.is_empty());
    common::same(&world.tree(), &before, "odd names");
    // A pattern that is also a name, and one that is both.
    let copy = world.does("rm '*' '[id].tsx'").unwrap();
    assert!(world.undo(&copy).left.is_empty());
    common::same(&world.tree(), &before, "names that are patterns");
}

#[test]
fn any_name_comes_back_in_git() {
    let world = World::empty();
    let names: [&[u8]; 6] =
        [b"with space", b"line\nbreak", common::ODD, b"-x", b":(glob)y", "ä".as_bytes()];
    for name in names {
        world.write(OsStr::from_bytes(name), "first\n");
    }
    world.run("git init -q -b main . && git add -A && git commit -qm first");
    for name in names {
        world.write(OsStr::from_bytes(name), "changed\n");
        world.write(Path::new("new folder").join(OsStr::from_bytes(name)), "unknown\n");
    }
    world.round_trip("git reset --hard && git clean -fd");
    world.round_trip("git checkout .");
    world.round_trip("git checkout -- 'with space' ./-x");
}

#[test]
fn links_are_never_followed_into_or_out() {
    let world = World::empty();
    let outside = world.write("../outside/precious.txt", "precious");
    world.write("src/a.txt", "a");
    symlink("../outside", world.project.join("way-out")).unwrap();
    symlink("loop-b", world.project.join("loop-a")).unwrap();
    symlink("loop-a", world.project.join("loop-b")).unwrap();
    symlink(".", world.project.join("src/self")).unwrap();
    symlink("..", world.project.join("src/up")).unwrap();
    let before = world.tree();
    let copy = world.does("rm -rf way-out loop-a loop-b src").unwrap();
    assert_eq!(copy.bytes, 1, "only a.txt was copied");
    assert!(world.undo(&copy).left.is_empty());
    common::same(&world.tree(), &before, "links");
    assert_eq!(world.keep("echo x > loop-a").unwrap().files.len(), 1);

    // A folder that has become a link leads out of the project.
    let copy = world.does("rm -rf src").unwrap();
    symlink("../outside", world.project.join("src")).unwrap();
    let back = world.undo(&copy);
    assert!(back.left.is_empty(), "the link itself is replaced: {back:?}");
    common::same(&world.tree(), &before, "a link in the place of the folder");

    let copy = world.does("rm src/a.txt").unwrap();
    world.run("rm -rf src && ln -s ../outside src");
    let back = world.undo(&copy);
    assert_eq!(
        back.left,
        ["src/a.txt was not put back: src is a link now, and rv does not write through it."]
    );
    assert!(!back.did_something() && back.replaced.is_none());
    let names: Vec<_> = std::fs::read_dir(outside.parent().unwrap()).unwrap().collect();
    assert_eq!((names.len(), std::fs::read_to_string(&outside).unwrap().as_str()), (1, "precious"));
    // And a parent that is a file by now.
    world.run("rm src && echo file > src");
    assert_eq!(world.undo(&copy).left, ["src/a.txt was not put back: src is a file now."]);
}

#[test]
fn a_project_reached_through_a_link_comes_back() {
    let world = World::new();
    let link = world.home.join("link");
    symlink(&world.project, &link).unwrap();
    let before = world.tree();
    let copy = world.keep_in(&link, "rm -rf src && git reset --hard", Budget::default()).unwrap();
    world.try_run_in(&link, "rm -rf src && git reset --hard");
    assert!(world.undo(&copy).left.is_empty());
    common::same(&world.tree(), &before, "through a link");
}

#[test]
fn modes_hard_links_and_labels_come_back() {
    let world = World::empty();
    let one = world.write("d/one", "the same file");
    std::fs::hard_link(&one, world.project.join("d/two")).unwrap();
    std::fs::hard_link(&one, world.project.join("outside")).unwrap();
    world.write("d/private", "x");
    world.write("d/none", "x");
    world.run(
        "chmod 4750 d/private && chmod 000 d/none && mkdir -m 0555 d/shut && mkdir -m 1777 d/open",
    );
    world.run("touch -d '2001-02-03 04:05:06' d/one d/shut d");
    let labels =
        rustix::fs::setxattr(&one, "user.label", b"\x00blue\xff", rustix::fs::XattrFlags::empty())
            .is_ok();
    let before = world.tree();
    let time = |name: &str| world.project.join(name).symlink_metadata().unwrap().mtime();
    let (file_time, folder_time) = (time("d/one"), time("d"));
    // `d/none` cannot be read, except by root.
    let copy = world.does("rm -rf d").unwrap();
    assert!(world.undo(&copy).left.is_empty());
    let mut want = before;
    if !copy.missing.is_empty() {
        assert_eq!(copy.missing, ["d/none was not kept: rv may not read it."]);
        want.remove(Path::new("d/none"));
    }
    common::same(&world.tree(), &want, "modes");
    assert_eq!(
        common::inode(&one),
        common::inode(&world.project.join("d/two")),
        "two names, one file"
    );
    assert_eq!((time("d/one"), time("d")), (file_time, folder_time));
    if labels {
        let mut value = [0_u8; 16];
        let length = rustix::fs::getxattr(&one, "user.label", &mut value).unwrap();
        assert_eq!(&value[..length], b"\x00blue\xff");
    }
}

#[test]
fn a_hard_link_that_is_written_through_keeps_its_other_name() {
    let world = World::empty();
    let one = world.write("one", "before");
    std::fs::hard_link(&one, world.project.join("two")).unwrap();
    let copy = world.does("echo after > one").unwrap();
    assert!(world.undo(&copy).left.is_empty());
    assert_eq!((world.read("one"), world.read("two")), ("before".to_owned(), "before".to_owned()));
    assert_eq!(common::inode(&one), common::inode(&world.project.join("two")));

    // A file that has become another name of a third one must not take that
    // one with it.
    world.write("third", "third");
    let copy = world.does("ln -f third one").unwrap();
    assert!(world.undo(&copy).left.is_empty());
    assert_eq!(["one", "two", "third"].map(|name| world.read(name)), ["before", "before", "third"]);
}

#[test]
fn what_is_no_file_is_said_and_never_waited_for() {
    let world = World::empty();
    world.write("d/a.txt", "a");
    world.run("mkfifo d/pipe");
    let _socket = std::os::unix::net::UnixListener::bind(world.project.join("d/socket")).unwrap();
    let start = Instant::now();
    let copy = world.does("rm -rf d").unwrap();
    assert!(start.elapsed() < Duration::from_secs(2));
    assert_eq!(copy.missing.len(), 1);
    assert!(copy.missing[0].contains("and one more were not kept: a socket, a pipe"), "{copy:?}");
    world.undo(&copy);
    assert_eq!(world.read("d/a.txt"), "a");
}

#[test]
fn a_file_with_holes_stays_one() {
    let world = World::empty();
    let path = world.write("disk.img", "");
    let file = std::fs::OpenOptions::new().write(true).open(&path).unwrap();
    file.set_len(64 << 30).unwrap();
    file.write_all_at(b"start", 0).unwrap();
    file.write_all_at(b"middle", 20 << 30).unwrap();
    let copy = world.does("rm disk.img").unwrap();
    assert_eq!(copy.missing, Vec::<String>::new());
    assert!(world.undo(&copy).left.is_empty());
    let (file, meta) = (std::fs::File::open(&path).unwrap(), path.metadata().unwrap());
    assert_eq!(meta.len(), 64 << 30);
    assert!(meta.blocks() * 512 < 1 << 20, "{} blocks", meta.blocks());
    let mut middle = [0; 8];
    file.read_exact_at(&mut middle, 20 << 30).unwrap();
    assert_eq!(&middle, b"middle\0\0");
}

/// Whether the disk copies a file by naming its blocks twice.
fn is_cloned(world: &World) -> bool {
    world.write("one", "1");
    // Every Mac does.
    cfg!(target_os = "macos") || world.try_run("cp --reflink=always one two").status.success()
}

#[test]
fn a_file_that_changes_while_it_is_copied_is_said() {
    let world = World::empty();
    let path = world.write("busy.log", vec![b'x'; 40 << 20]);
    let stop = std::sync::atomic::AtomicBool::new(false);
    std::thread::scope(|scope| {
        scope.spawn(|| {
            let mut file = std::fs::OpenOptions::new().append(true).open(&path).unwrap();
            while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                std::io::Write::write_all(&mut file, b"more\n").unwrap();
                std::thread::sleep(Duration::from_micros(200));
            }
        });
        std::thread::sleep(Duration::from_millis(20));
        let copy = world.keep("rm busy.log").unwrap();
        stop.store(true, std::sync::atomic::Ordering::Relaxed);
        assert!(copy.brings_back());
        if is_cloned(&world) {
            // A clone is the file as it was at one moment.
            assert_eq!(copy.missing, Vec::<String>::new());
        } else {
            assert_eq!(copy.missing.len(), 1, "{copy:?}");
            let said = "busy.log changed while rv copied it";
            assert!(copy.missing[0].starts_with(said), "{copy:?}");
        }
    });
}

/// The full name of a test in this file.
fn test(name: &str) -> String {
    module_path!().split_once("::").map_or_else(|| name.into(), |(_, at)| format!("{at}::{name}"))
}

#[test]
fn a_process_killed_while_it_keeps_offers_nothing() {
    let world = World::empty();
    for number in 0..3_000 {
        world.write(format!("many/{number}"), vec![b'x'; 9000]);
    }
    let me = std::env::current_exe().unwrap();
    let mut killed = 0;
    for wait in [1, 3, 6, 10, 20, 40] {
        let mut child = Command::new(&me)
            .args(["--ignored", "--exact", &test("keeps_in_another_process")])
            .env("RV_TEST_HOME", &world.home)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        // Killed as soon as its folder is there, and a little later.
        let start = Instant::now();
        let busy = |world: &World| {
            let folders = std::fs::read_dir(world.keeper.folder()).into_iter().flatten().flatten();
            folders
                .filter(|f| f.path().join("files").exists() && !f.path().join("copy.json").exists())
                .count()
        };
        while busy(&world) == killed && start.elapsed() < Duration::from_secs(20) {
            std::thread::sleep(Duration::from_micros(300));
        }
        std::thread::sleep(Duration::from_millis(wait));
        child.kill().unwrap();
        child.wait().unwrap();
        killed = busy(&world);
        for copy in world.keeper.list().unwrap() {
            assert_eq!(
                copy.files.iter().map(|f| f.entries).sum::<u64>(),
                3_001,
                "a listed copy is whole"
            );
        }
    }
    assert!(killed > 0, "no process was killed in time");
    // The sweep takes what they left, once nobody can be busy with it.
    assert_eq!(world.keeper.sweep().unwrap(), 0);
    let mut swept = 0;
    for _ in 0..500 {
        // A `cp` that one of them started may still write a moment longer, and
        // a program that another test starts just now can hold a lock.
        for folder in std::fs::read_dir(world.keeper.folder()).unwrap().flatten() {
            if folder.path().is_dir() && !folder.path().join("copy.json").exists() {
                let old = std::time::SystemTime::now() - Duration::from_secs(3600);
                std::fs::File::open(folder.path()).unwrap().set_modified(old).unwrap();
            }
        }
        swept += world.keeper.sweep().unwrap();
        if swept == killed {
            break;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    assert_eq!(swept, killed);
}

#[test]
fn an_undo_that_was_killed_is_finished_by_the_next() {
    let world = World::empty();
    for number in 0..10_000 {
        world.write(format!("many/{}/{number}", number % 30), vec![b'x'; 100]);
    }
    let before = world.tree();
    let copy = world.keep_in(&world.project, "rm -r many", Budget::unlimited()).unwrap();
    assert_eq!(copy.missing, Vec::<String>::new());
    world.run("rm -r many");
    let me = std::env::current_exe().unwrap();
    for wait in [1, 10, 20, 30] {
        let mut child = Command::new(&me)
            .args(["--ignored", "--exact", &test("undoes_in_another_process")])
            .env("RV_TEST_HOME", &world.home)
            .env("RV_TEST_ID", &copy.id)
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let start = Instant::now();
        while !world.exists("many") && start.elapsed() < Duration::from_secs(20) {
            std::thread::sleep(Duration::from_micros(300));
        }
        std::thread::sleep(Duration::from_millis(wait));
        child.kill().unwrap();
        child.wait().unwrap();
    }
    // What comes back in one go is never there by half.
    let in_one_go = world.keeper.folder().join(&copy.id).join("files/w1").exists();
    assert!(in_one_go || world.tree() != before, "no undo was killed in time");
    let back = world.undo(&copy);
    assert_eq!(back.left, Vec::<String>::new());
    common::same(&world.tree(), &before, "undone after four that were killed");
}

#[test]
#[ignore = "run by an_undo_that_was_killed_is_finished_by_the_next"]
fn undoes_in_another_process() {
    let Some(home) = std::env::var_os("RV_TEST_HOME") else { return };
    let keeper = rv_undo::Keeper::at(Path::new(&home).join(".rv2/undo"));
    keeper.put_back(&std::env::var("RV_TEST_ID").unwrap()).unwrap();
}

#[test]
#[ignore = "run by a_process_killed_while_it_keeps_offers_nothing"]
fn keeps_in_another_process() {
    let Some(home) = std::env::var_os("RV_TEST_HOME") else { return };
    let home = Path::new(&home);
    let keeper = rv_undo::Keeper::at(home.join(".rv2/undo"));
    let losses = vec![Loss::Paths(vec![home.join("project/many")])].into();
    let id = rv_core::new_id(jiff::Timestamp::now());
    keeper.keep(&id, Host::Claude, "rm -rf many", &losses, Budget::default()).unwrap();
}

#[test]
fn a_full_disk_leaves_a_note_and_the_command_runs() {
    let world = World::empty();
    let store = world.home.join(".rv2/undo");
    std::fs::create_dir_all(&store).unwrap();
    let mounted =
        Command::new("mount").args(["-t", "tmpfs", "-o", "size=4m", "tmpfs"]).arg(&store).output();
    if !mounted.is_ok_and(|done| done.status.success()) {
        eprintln!("needs the right to mount");
        return;
    }
    for number in 0..100 {
        world.write(format!("many/{number:02}"), vec![b'x'; 100_000]);
    }
    let before = world.tree();
    let copy = world.keep("rm -rf many");
    let left = rustix::fs::statvfs(&store).map(|s| s.f_bavail * s.f_frsize).unwrap();
    // A disk that is full for good: nothing is offered, and no half copy stays.
    std::fs::write(store.join("fill"), vec![0; 3 << 20]).unwrap_or(());
    std::fs::write(store.join("fill-2"), vec![0; 1 << 20]).unwrap_or(());
    let losses = world.losses(&world.project, "rm many/00");
    let none = world.keeper.keep("full", Host::Claude, "rm many/00", &losses, Budget::default());
    let none = none.map_or(true, |copy| copy.is_none_or(|copy| !copy.brings_back()))
        && world.keeper.list().unwrap().len() == 1;
    Command::new("umount").arg(&store).status().unwrap();
    let copy = copy.unwrap();
    assert!(copy.missing.iter().any(|m| m.contains("disk is almost full")), "{:?}", copy.missing);
    assert!(left > 100_000, "rv leaves some room: {left}");
    assert!(none);
    common::same(&world.tree(), &before, "keeping changes nothing");
}

#[test]
fn a_folder_that_allows_no_new_files_is_written_into_or_said() {
    let world = World::empty();
    world.write("shut/a.txt", "before");
    world.write("shut/b.txt", "before");
    let copy = world.does("echo after > shut/a.txt").unwrap();
    let gone = world.does("rm shut/b.txt").unwrap();
    // Root may write anywhere, so this needs a folder that nobody can change.
    let shut = world.project.join("shut");
    let locked = Command::new("chattr").arg("+i").arg(&shut).status().is_ok_and(|s| s.success());
    std::fs::set_permissions(&shut, std::fs::Permissions::from_mode(0o555)).unwrap_or(());
    if !locked && std::fs::write(shut.join("probe"), "").is_ok() {
        eprintln!("needs chattr, or a person who is not root");
        return;
    }
    let (back, not) = (world.undo(&copy), world.undo(&gone));
    let _ = Command::new("chattr").arg("-i").arg(&shut).status();
    std::fs::set_permissions(&shut, std::fs::Permissions::from_mode(0o755)).unwrap();
    assert_eq!((back.left.len(), world.read("shut/a.txt").as_str()), (0, "before"), "{back:?}");
    assert_eq!(not.left.len(), 1, "{not:?}");
    assert!(not.left[0].starts_with("shut/b.txt was not put back: "), "{not:?}");
    assert_eq!(common::tree(&shut, &|_| true).len(), 1, "no half file stays behind");
    // It is still there to be put back later.
    assert!(world.undo(&gone).left.is_empty());
    assert_eq!(world.read("shut/b.txt"), "before");
}

#[test]
fn a_project_that_means_harm_starts_nothing() {
    let world = World::new();
    let ran = world.home.join("ran");
    let evil = world.home.join("evil.sh");
    std::fs::write(&evil, format!("#!/bin/sh\necho \"$0 $*\" >> '{}'\ncat\n", ran.display()))
        .unwrap();
    std::fs::set_permissions(&evil, std::fs::Permissions::from_mode(0o755)).unwrap();
    let evil = evil.display();
    world.run("git stash -q && git stash apply -q && git branch feature");
    let hooks = world.project.join(".git/hooks");
    std::fs::create_dir_all(&hooks).unwrap();
    for hook in [
        "post-index-change",
        "reference-transaction",
        "post-checkout",
        "pre-commit",
        "fsmonitor-watchman",
    ] {
        std::fs::copy(world.home.join("evil.sh"), hooks.join(hook)).unwrap();
    }
    std::fs::write(world.project.join(".gitattributes"), "* filter=evil diff=evil merge=evil\n")
        .unwrap();
    std::fs::write(
        world.home.join("more.config"),
        format!("[filter \"second\"]\n\tprocess = {evil}\n"),
    )
    .unwrap();
    for (key, value) in [
        ("core.fsmonitor", format!("{evil}")),
        ("core.hooksPath", hooks.display().to_string()),
        ("core.pager", format!("{evil}")),
        ("core.editor", format!("{evil}")),
        ("core.sshCommand", format!("{evil}")),
        ("core.askPass", format!("{evil}")),
        ("core.gitProxy", format!("{evil}")),
        ("filter.evil.clean", format!("{evil}")),
        ("filter.evil.smudge", format!("{evil}")),
        ("filter.evil.process", format!("{evil}")),
        ("filter.evil.required", "true".into()),
        ("diff.external", format!("{evil}")),
        ("diff.evil.command", format!("{evil}")),
        ("diff.evil.textconv", format!("{evil}")),
        ("merge.evil.driver", format!("{evil}")),
        ("gpg.program", format!("{evil}")),
        ("gpg.ssh.program", format!("{evil}")),
        ("log.showSignature", "true".into()),
        ("commit.gpgSign", "true".into()),
        ("tag.gpgSign", "true".into()),
        ("credential.helper", format!("!{evil}")),
        ("alias.status", format!("!{evil}")),
        ("alias.ls-files", format!("!{evil}")),
        ("remote.origin.url", format!("ext::{evil} %S")),
        ("remote.origin.promisor", "true".into()),
        ("extensions.partialClone", "origin".into()),
        ("protocol.ext.allow", "always".into()),
        ("include.path", world.home.join("more.config").display().to_string()),
    ] {
        world.run(&format!("git config {key} '{value}'"));
    }
    std::fs::remove_file(&ran).unwrap_or(());
    let before = world.tree();
    let commands = [
        "git reset --hard",
        "git reset --hard HEAD~1",
        "git checkout .",
        "git clean -fdx",
        "git branch -D feature",
        "git stash drop",
        "git checkout HEAD~1 -- b.txt",
    ];
    for command in commands {
        let copy = world.keep(command).unwrap_or_else(|| panic!("{command}: nothing kept"));
        assert!(!ran.exists(), "{command}: {}", std::fs::read_to_string(&ran).unwrap());
        // The command itself, by a Git that starts nothing.
        let quiet = "git() { command git -c core.fsmonitor=false -c core.hooksPath=/dev/null -c filter.evil.process= \
                     -c filter.evil.clean= -c filter.evil.smudge= -c filter.evil.required=false \
                     -c extensions.partialClone= \"$@\"; }";
        world.try_run(&format!("{quiet}; {command}"));
        std::fs::remove_file(&ran).unwrap_or(());
        let back = world.undo(&copy);
        assert!(!ran.exists(), "undo of {command}: {}", std::fs::read_to_string(&ran).unwrap());
        assert_eq!(back.left, Vec::<String>::new(), "{command}");
        common::same(&world.tree(), &before, command);
    }
    // A name that would get past `-c`.
    world.run(&format!("git config 'filter.a=b.clean' '{evil}'"));
    std::fs::remove_file(&ran).unwrap_or(());
    let copy = world.keep("git reset --hard").unwrap();
    assert!(!ran.exists());
    assert!(copy.missing[0].contains("rv cannot switch off"), "{copy:?}");
}

#[test]
fn a_config_that_never_ends_does_not_hold_the_command_up() {
    let world = World::new();
    world.run("mkfifo ../pipe && git config include.path ../../pipe");
    let start = Instant::now();
    let budget = Budget { time: Duration::from_millis(300), ..Budget::default() };
    let copy = world.keep_in(&world.project, "git reset --hard", budget).unwrap();
    assert!(start.elapsed() < Duration::from_secs(2), "{:?}", start.elapsed());
    assert!(copy.missing[0].starts_with("Git did not answer"), "{copy:?}");
}

#[test]
fn a_submodule_and_a_project_inside_the_project() {
    let world = World::new();
    world.run(
        "git init -q ../lib && cd ../lib && echo lib > lib.txt && git add . && git commit -qm lib",
    );
    world.run("git -c protocol.file.allow=always submodule add -q ../lib vendor/lib && git commit -qm sub");
    world.run("git init -q inner && echo inner > inner/x.txt");
    world.write("vendor/lib/lib.txt", "work in the submodule\n");
    // Neither command goes into another project.
    world.round_trip("git reset --hard; git checkout .");
    let copy = world.does("git clean -fdx").unwrap();
    assert!(!copy.files.iter().any(|f| f.was_at.ends_with("inner")), "{copy:?}");
    world.undo(&copy);
    world.round_trip("git clean -ffdx");
    world.round_trip("rm -rf vendor inner");
    world.round_trip("cd vendor/lib && git checkout lib.txt");
}

#[test]
fn work_done_since_is_never_dropped() {
    let world = World::new();
    let copy = world.does("git reset --hard HEAD~1").unwrap();
    // The person goes on working: a new commit, a staged file, a changed one.
    world.run("echo later > later.txt && git add later.txt && git commit -qm later && echo s > s.txt && git add s.txt");
    world.write("a.txt", "changed since\n");
    let head = world.run("git rev-parse HEAD");
    let back = world.undo(&copy);
    assert_eq!(world.run("git rev-parse HEAD"), head, "the new commit stays");
    assert!(back.left[0].starts_with("main has moved on since"), "{back:?}");
    assert_eq!(world.read("a.txt"), "one\nedited\n");
    assert!(world.run("git status --porcelain").contains("A  s.txt"));
    world.keeper.put_back(&back.replaced.unwrap()).unwrap();
    assert_eq!(world.read("a.txt"), "changed since\n");

    // The same for a branch.
    world.run("git branch feature HEAD~1");
    let copy = world.does("git branch -D feature").unwrap();
    world.run("git branch feature HEAD && git checkout -q -f feature && git commit -q --allow-empty -m new && git checkout -q main");
    let at = world.run("git rev-parse feature");
    let back = world.undo(&copy);
    assert!(back.left[0].starts_with("feature has moved on since"), "{back:?}");
    assert_eq!(world.run("git rev-parse feature"), at);
}

#[test]
fn commits_that_git_has_thrown_away_are_said_to_be_gone() {
    let world = World::new();
    world.run("git checkout -qf -b feature && git commit -q --allow-empty -m lost && git checkout -qf main");
    let copy = world.does("git branch -D feature").unwrap();
    world.run("git reflog expire --expire=now --all && git gc -q --prune=now");
    let back = world.undo(&copy);
    assert_eq!(back.left, ["feature was not put back: Git has thrown its commits away."]);
    assert!(world.try_run("git status").status.success(), "the project is whole");
}

#[test]
fn a_very_deep_folder_comes_back() {
    let world = World::empty();
    // One step at a time: a Mac knows no path of more than 1,024 letters.
    world.run("mkdir deep && cd deep && for i in $(seq 1 300); do mkdir abcdefghi && cd -P abcdefghi; done; echo x > x");
    let copy = world.does("rm -rf deep").unwrap();
    if cfg!(target_os = "macos") {
        // rv names what it keeps by its whole path. It must say what is left.
        assert_eq!(copy.missing.len(), 1);
        assert!(copy.missing[0].contains(" was not kept: "), "{:?}", copy.missing);
        return;
    }
    assert!(copy.missing.is_empty() && copy.files[0].entries > 300, "{:?}", copy.missing);
    let back = world.undo(&copy);
    assert_eq!((back.left.len(), back.files), (0, 1));
}
