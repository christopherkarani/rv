//! A command that does not say what it deletes: rv keeps the project, and undo
//! brings back only what is missing.
#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use std::path::Path;

use common::World;
use rv_undo::{Budget, Copy, Doubt, Folders, Losses, losses_in_scripts};

/// What a copy would bring back now, by name.
fn gone(world: &World, copy: &Copy) -> Vec<String> {
    let now = world.keeper.now(copy.clone());
    let name =
        |path: &Path| path.strip_prefix(&world.project).unwrap_or(path).display().to_string();
    now.files.iter().map(|file| name(&file.was_at)).collect()
}

#[test]
fn only_what_is_missing_comes_back() {
    let world = World::new();
    let copy = world.keep("rm -rf \"$OUT\"").unwrap();
    assert_eq!((gone(&world, &copy), &*copy.missing), (vec![], &[][..]));
    let before = world.tree();
    world.run("rm -r src notes; rm link debug.log; : > unknown.txt");
    world.run("echo later > b.txt; echo new > c.txt; chmod 600 a.txt; git commit -qam later");
    let git = world.git_state();
    assert_eq!(gone(&world, &copy), ["debug.log", "link", "notes", "src", "unknown.txt"]);
    let back = world.undo(&copy);
    assert_eq!(back.left, Vec::<String>::new());
    let after = world.tree();
    for name in ["src/deep/x.txt", "src/main.rs", "notes", "notes/n.md", "link", "unknown.txt"] {
        assert_eq!(after[Path::new(name)], before[Path::new(name)], "{name}");
    }
    // What was done since then stays.
    assert_eq!((world.read("b.txt").as_str(), world.read("c.txt").as_str()), ("later\n", "new\n"));
    assert_ne!(after[Path::new("a.txt")], before[Path::new("a.txt")]);
    assert_eq!(world.run("git log -1 --format=%s"), "later\n");
    assert!(git.contains("branch.head main"));
    // And back again.
    world.keeper.put_back(&back.replaced.unwrap()).unwrap();
    assert!(!world.exists("src") && !world.exists("link") && world.read("unknown.txt").is_empty());
}

#[test]
fn a_whole_project_comes_back_with_its_history() {
    let world = World::new();
    let (tree, git) = (world.tree(), world.git_state());
    let copy = world.keep("rm -rf \"$OUT\"").unwrap();
    std::fs::remove_dir_all(&world.project).unwrap();
    assert_eq!(gone(&world, &copy), ["", ".git"]);
    let back = world.undo(&copy);
    assert_eq!(back.left, Vec::<String>::new());
    common::same(&world.tree(), &tree, "the project");
    assert_eq!(world.git_state(), git);
}

/// Half of a `.git` from then and half from now fit nothing.
#[test]
fn gits_own_files_come_back_whole_or_not_at_all() {
    let world = World::new();
    world.run("git tag old");
    let copy = world.keep("rm -rf \"$OUT\"").unwrap();
    world.run("git tag -d old; git pack-refs --all; rm .git/description");
    assert_eq!(gone(&world, &copy), [""; 0]);
    world.undo(&copy);
    assert!(!world.exists(".git/description") && world.run("git tag").is_empty());

    // Too much for the budget.
    let budget = Budget { entries: 40, ..Budget::default() };
    let copy = world.keep_in(&world.project, "rm -rf \"$OUT\"", budget).unwrap();
    assert_eq!(copy.missing, Vec::<String>::new());
    std::fs::remove_dir_all(&world.project).unwrap();
    let back = world.undo(&copy);
    assert_eq!(back.left, [".git was not kept: it was too big, or there was no time for it."]);
    assert!(world.exists("src/main.rs") && !world.exists(".git"));
}

/// Git has the rest.
#[test]
fn what_git_does_not_have_is_kept_first() {
    let world = World::new();
    world.run("mkdir many; for i in $(seq 200); do echo $i > many/$i; done; git add many");
    world.run("git commit -qm many; mkdir drafts; echo mine > drafts/1.md; mkdir node_modules");
    world.write("node_modules/x/index.js", "x");
    let budget = Budget { entries: 60, ..Budget::default() };
    let copy = world.keep_in(&world.project, "rm -rf \"$OUT\"", budget).unwrap();
    assert!(copy.missing[0].starts_with("The rest of "), "{:?}", copy.missing);
    world.run("rm -r *");
    world.undo(&copy);
    assert_eq!(world.read("drafts/1.md"), "mine\n");
    assert_eq!(world.read("a.txt"), "one\nedited\n");
    // Tools make that again.
    assert!(!world.exists("node_modules"));
}

/// The same when the command names what goes.
#[test]
fn what_nobody_else_has_goes_before_a_large_folder() {
    for command in ["rm -rf many drafts .env", "rm -rf many; rm -r drafts; rm .env"] {
        let world = World::new();
        world.run("mkdir many; for i in $(seq 200); do echo $i > many/$i; done; git add many");
        world.run("git commit -qm many; mkdir drafts many/new; echo mine > drafts/1.md");
        world.run("echo KEY=1 > .env; echo changed >> many/77; echo x > many/new/x");
        let budget = Budget { entries: 60, ..Budget::default() };
        let copy = world.keep_in(&world.project, command, budget).unwrap();
        assert!(copy.missing[0].starts_with("The rest of "), "{:?}", copy.missing);
        world.run(command);
        world.undo(&copy);
        assert_eq!(world.read("drafts/1.md"), "mine\n", "{command}");
        assert_eq!(world.read("many/77"), "77\nchanged\n", "{command}");
        assert_eq!(
            (world.read("many/new/x"), world.read(".env")),
            ("x\n".into(), "KEY=1\n".into())
        );
    }
}

/// Several folders of a large project come back exactly, whatever Git lacks of
/// them and however their names overlap.
#[test]
fn folders_of_a_large_project_come_back_exactly() {
    for command in [
        "rm -rf lib/1 lib/2",
        "rm -rf lib/1 src lib/2 lib/3",
        "rm -rf node_modules src lib/2",
        "rm -rf lib lib/1 lib/3",
        "rm -rf lib/1 lib/3 lib",
        "rm -rf lib/3 lib/3/new lib/2",
        "rm -rf lib/empty lib/1",
        "rm -rf lib/1 lib/empty lib/2 a.txt",
        "find lib/1 lib/2 -delete",
        "cd lib && rm -rf 1 2 ../notes",
        "rm -rf lib/1; rm -rf lib/2 out",
        "rm -rf lib/1 lib/none lib/2",
    ] {
        let world = World::new();
        world.run("mkdir -p lib/{1,2,3}; for i in {1..90}; do echo $i > lib/1/$i; done");
        world.run("cp lib/1/* lib/2; cp lib/1/1 lib/3; git add lib; git commit -qm lib");
        world.run("mkdir -p lib/empty lib/3/new/deep node_modules/x; echo x > node_modules/x/x");
        world.run("echo n > lib/3/new/n; ln -s n lib/3/new/link; echo changed >> lib/3/1");
        // More than half of what a copy may hold is in the project, and it fits.
        let budget = Budget { entries: 340, ..Budget::default() };
        let before = world.tree();
        let copy = world.keep_in(&world.project, command, budget).unwrap();
        assert_eq!(copy.missing, [""; 0], "{command}");
        world.run(command);
        assert_ne!(world.tree(), before, "{command}");
        assert_eq!(world.undo(&copy).left, [""; 0], "{command}");
        common::same(&world.tree(), &before, command);
    }
}

#[test]
fn a_home_folder_is_never_kept_whole() {
    let world = World::new();
    std::fs::write(world.home.join("letter.txt"), "x").unwrap();
    let losses = |command: &str| {
        let reading = rv_shell::read(command, &rv_shell::Limits::default());
        let known = Folders { start: &world.home, home: &world.home, project: None };
        rv_undo::losses(&reading, &known)
    };
    let keeper = world.keeper.clone().started_in(&world.home);
    for command in ["rm -rf \"$OUT\"", "cd /; rm -rf \"$OUT\"", "cd /usr/lib; rm -rf \"$OUT\""] {
        let losses = losses(command);
        assert!(losses.has_unnamed());
        let copy =
            keeper.keep(&world.id(), rv_core::Host::Claude, command, &losses, Budget::default());
        assert_eq!(copy.unwrap(), None, "{command}");
    }
    // A folder that the command names is.
    let command = "rm $(find project -name '*.md')";
    let copy = keeper
        .keep(&world.id(), rv_core::Host::Claude, command, &losses(command), Budget::default())
        .unwrap()
        .unwrap();
    std::fs::remove_file(world.project.join("notes/n.md")).unwrap();
    assert_eq!(gone(&world, &copy), ["notes/n.md"]);
}

const TWO_HOURS: std::time::Duration = std::time::Duration::from_secs(2 * 60 * 60);

fn date(at: &Path, then: std::time::SystemTime) {
    std::fs::File::options().write(true).open(at).unwrap().set_modified(then).unwrap();
}

/// Makes a file as old as a project's own.
fn age(at: &Path) {
    date(at, std::time::SystemTime::now() - TWO_HOURS);
}

/// What a script writes over is kept when the script itself is new.
#[test]
fn a_new_script_is_read_for_what_it_writes_over() {
    let shell = "echo gone > notes/n.md\ncp a.txt src/main.rs\necho x > fresh.log\n";
    let python = "open('notes/n.md', 'w').write('gone')\n";
    for (name, text, command) in [
        ("one.sh", shell, "bash one.sh"),
        ("one.py", python, "python3 one.py"),
        ("outer.sh", "echo gone > notes/n.md\n", "sh outer.sh"),
    ] {
        let world = World::new();
        world.write(name, text);
        let before = world.tree();
        let read = |text: &str| rv_shell::read(text, &rv_shell::Limits::default());
        let losses = |world: &World| {
            let known =
                Folders { start: &world.project, home: &world.home, project: Some(&world.project) };
            losses_in_scripts(&read(command), &known, &read)
        };
        let found = losses(&world);
        assert_eq!(found.doubt, Doubt::None, "{command}");
        let kept =
            world.keeper.keep("1", rv_core::Host::Claude, command, &found, Budget::default());
        world.run(command);
        assert_ne!(world.tree()[Path::new("notes/n.md")], before[Path::new("notes/n.md")]);
        world.undo(&kept.unwrap().unwrap());
        for file in ["notes/n.md", "src/main.rs"] {
            assert_eq!(world.tree()[Path::new(file)], before[Path::new(file)], "{command}: {file}");
        }
        // One that has been there for a while writes what it writes each time.
        age(&world.project.join(name));
        assert!(losses(&world).named.is_empty(), "{command}");
        // A clock that was wrong says nothing about its age.
        date(&world.project.join(name), std::time::SystemTime::now() + TWO_HOURS);
        assert!(!losses(&world).named.is_empty(), "{command}");
    }
}

/// The scripts a command starts, and what they delete.
#[test]
fn scripts_are_read_for_what_they_delete() {
    let world = World::new();
    world.write(
        "clean.sh",
        "#!/bin/bash\ncd \"$(dirname \"$0\")\"\nrm -rf src notes\necho x > a.txt\n",
    );
    world.write("tools/one.py", "import shutil\nshutil.rmtree('src')\nopen('a.txt', 'w')\n");
    world.write("tools/some.py", "import shutil, sys\nshutil.rmtree(sys.argv[1])\n");
    world.write("tools/shell.py", "import os\nos.system('rm -rf src')\n");
    world.write("tools/runs.js", "require('child_process').execSync('bash clean.sh')\n");
    world.write("tools/moves.py", "import shutil\nshutil.move('src', '/tmp/x')\n");
    world.write("tools/pack/__main__.py", "import os\nos.remove('a.txt')\n");
    world.write("bare", "#!/usr/bin/env python3\nimport os\nos.system('rm -rf src')\n");
    world.write("tools/chain.sh", "python3 tools/moves.py\n");
    world.write("tools/log.sh", "rm -f \"$LOG\"\necho hi\n");
    world.write("tools/outer.sh", "./clean.sh\n");
    world.write("tools/given.sh", "for f in \"$@\"; do\n  rm -r \"$f\"\ndone\n");
    world.write("tools/first.sh", "rm -rf \"$1\"\n");
    world.write("tools/clean.js", "require('x').go()\n");
    world.write("tools/each.py", "for p in Path('src').iterdir():\n    p.unlink()\n");
    world.write(
        "Makefile",
        "OUT ?= out\nall:\n\techo\nclean: more\n\t@rm -rf $(OUT)\nmore:\n\t-$(MAKE) -C sub clean\n",
    );
    world.write("sub/Makefile", "clean:\n\trm -rf ../src\n");
    let scripts = "{\"clean\": \"rm -rf src\", \"prebuild\": \"rimraf out\", \"build\": \"tsc\"}";
    world.write("package.json", format!("{{\"scripts\": {scripts}}}"));
    for script in ["clean.sh", "tools/one.py"] {
        age(&world.project.join(script));
    }
    std::process::Command::new("mkfifo").arg(world.project.join("pipe.sh")).status().unwrap();

    let read = |text: &str| rv_shell::read(text, &rv_shell::Limits::default());
    let of = |command: &str| -> (Vec<String>, Doubt) {
        let known =
            Folders { start: &world.project, home: &world.home, project: Some(&world.project) };
        let Losses { named, doubt, .. } = losses_in_scripts(&read(command), &known, &read);
        let names = named.iter().flat_map(|loss| match loss {
            rv_undo::Loss::Paths(paths) => paths.clone(),
            other => panic!("{command}: {other:?}"),
        });
        let name = |path: std::path::PathBuf| {
            let path = path.canonicalize().unwrap();
            path.strip_prefix(&world.project).unwrap().display().to_string()
        };
        (names.map(name).collect(), doubt)
    };
    for (command, names, doubt) in [
        ("bash clean.sh", &["src", "notes"][..], Doubt::None),
        ("./clean.sh --all", &["src", "notes"], Doubt::None),
        ("cd tools && ../clean.sh", &["src", "notes"], Doubt::None),
        ("bash tools/outer.sh", &["src", "notes"], Doubt::None),
        ("python3 tools/one.py", &["src"], Doubt::None),
        ("python3 tools/some.py out", &[], Doubt::Perhaps),
        ("python3 tools/each.py", &[], Doubt::Perhaps),
        ("python3 tools/shell.py", &["src"], Doubt::None),
        ("python3 -I tools/shell.py", &["src"], Doubt::None),
        ("./bare", &["src"], Doubt::None),
        ("node tools/runs.js", &["src", "notes"], Doubt::None),
        ("bash tools/chain.sh", &["src"], Doubt::None),
        ("python3 -m tools.one", &["src"], Doubt::None),
        ("python3 -m tools.pack", &["a.txt"], Doubt::None),
        ("PYTHONPATH=x:tools python3 -m one -v", &["src"], Doubt::None),
        ("export PYTHONPATH=x:tools; python3 -m one -v", &["src"], Doubt::None),
        ("bash tools/given.sh src notes", &["src", "notes"], Doubt::None),
        ("bash -e tools/first.sh 'src' notes", &["src"], Doubt::None),
        ("make clean", &["src", "out"], Doubt::Perhaps),
        ("make -C sub clean", &["src"], Doubt::None),
        ("make clean OUT=notes", &["src", "notes"], Doubt::Perhaps),
        ("make", &[], Doubt::None),
        ("make -f - <<'E'\nx:\n\trm -rf src\nE", &["src"], Doubt::None),
        ("node tools/clean.js", &[], Doubt::Perhaps),
        ("bash tools/log.sh", &[], Doubt::None),
        ("npm run clean", &["src"], Doubt::None),
        ("pnpm build", &["out"], Doubt::None),
        ("npm test", &[], Doubt::None),
        ("printf 'rm -rf src\\n' > x.sh; bash x.sh", &["src"], Doubt::None),
        ("cat > x.sh <<'E'\nrm -rf out\nE\nsh x.sh", &["out"], Doubt::None),
        ("bash missing.sh; bash pipe.sh; python3 -m pytest", &[], Doubt::None),
        ("ssh host ./clean.sh", &[], Doubt::None),
    ] {
        let names: Vec<String> = names.iter().map(ToString::to_string).collect();
        assert_eq!(of(command), (names, doubt), "{command}");
    }
}
