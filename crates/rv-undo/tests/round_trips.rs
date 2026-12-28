//! What a command takes away comes back: every file byte for byte, with its
//! mode, its links and its Git status.
#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use common::World;

#[test]
fn files_that_are_deleted_or_written_over_come_back() {
    for command in [
        "rm -rf src",
        "rm -rf notes",
        "rm -rf out debug.log",
        "rm a.txt unknown.txt link",
        "rm -rf *",
        "rm -rf ../project/src",
        "rm -rf ./*.txt notes/",
        "rm -f src/deep/x.txt && rmdir src/deep",
        "echo gone > a.txt",
        "> a.txt",
        "echo gone >| run.sh",
        ": > unknown.txt",
        "mv a.txt b.txt",
        "mv -f unknown.txt run.sh",
        "cp -r src/deep/x.txt src/main.rs",
        "cp b.txt link",
        "ln -sf b.txt a.txt",
        "ln -sfn src link",
        if cfg!(target_vendor = "apple") {
            "sed -i '' s/edited/changed/ a.txt b.txt"
        } else {
            "sed -i s/edited/changed/ a.txt b.txt"
        },
        "tee a.txt < b.txt > /dev/null",
        "truncate -s 1 a.txt",
        "find . -name '*.txt' -delete",
        "find src -type f -exec rm {} +",
        "find . -name '*.md' | xargs rm",
        "python3 -c \"import shutil; shutil.rmtree('src')\"",
        "dd if=/dev/null of=a.txt 2> /dev/null",
    ] {
        World::new().round_trip(command);
    }
}

/// The old file holds keys that are nowhere else.
#[test]
fn a_file_of_keys_that_is_fetched_again_comes_back() {
    let world = World::new();
    for (file, command) in [
        (".env.local", "vercel env pull"),
        (".env.local", "vercel env pull .env.local --yes"),
        (".env", "npx vercel env pull .env --environment=production"),
    ] {
        world.write(file, "OWN=1\n");
        let before = world.tree();
        let copy = world.keep(command).unwrap();
        world.write(file, "FETCHED=1\n");
        world.undo(&copy);
        common::same(&world.tree(), &before, command);
    }
}

/// So many that they are copied several at once, with everything among them
/// that is copied by itself.
#[test]
fn a_big_folder_comes_back_the_same() {
    let world = World::new();
    world.run(
        "mkdir many && cd many && for f in 1 2 3 4 5 6 7 8; do mkdir -p $f/in; \
         seq 1 400 | split -l 1 -a 3 - $f/in/f; done; \
         chmod 400 1/in/faaa; chmod 755 2/in/fabc; [ $(id -u) != 0 ] || chmod 040 3/in/faaa; touch -t 202001010101 4/in/fa*; \
         ln 5/in/faaa 5/twin; ln -s in/faaa 6/link; : > 7/empty; \
         head -c 300000 /dev/zero > 8/large; truncate -s 10M 8/holes",
    );
    let back = world.round_trip("rm -rf many");
    assert_eq!((back.files, back.left.len()), (3205, 0));
}

/// The bytes are counted before a file is copied beside others.
#[test]
fn a_big_folder_over_the_budget_is_kept_up_to_it() {
    let world = World::empty();
    world.run("mkdir many && seq -w 1 300 | split -l 1 -a 3 - many/f");
    let whole = world.keep("rm -rf many").unwrap().bytes;
    let budget = rv_undo::Budget { bytes: whole / 2, ..rv_undo::Budget::default() };
    let copy = world.keep_in(&world.project, "rm -rf many", budget).unwrap();
    // On a disk that makes clones, nothing is written.
    let kept = copy.files[0].entries;
    assert!(kept == 301 || kept == 151, "{kept}: {:?}", copy.missing);
    assert_eq!(kept == 301, copy.missing.is_empty(), "{:?}", copy.missing);
}

#[test]
fn a_file_that_moves_twice_is_not_lost() {
    let world = World::new();
    let copy = world.does("mv a.txt src/ && mv src/a.txt src/main.rs").unwrap();
    world.undo(&copy);
    assert_eq!(
        (world.read("a.txt").as_str(), world.read("src/main.rs").as_str()),
        ("one\nedited\n", "fn main() {}\n")
    );
}

#[test]
fn work_that_git_throws_away_comes_back() {
    for command in [
        "git reset --hard",
        "git reset --hard HEAD~1",
        "git reset --hard $(git rev-parse HEAD~1)",
        "B=HEAD~1; git reset --hard $B",
        "git checkout .",
        "git checkout -- a.txt",
        "git checkout a.txt",
        "git checkout HEAD -- b.txt",
        "git checkout HEAD~1 -- b.txt a.txt",
        "git checkout -f",
        "git restore .",
        "git restore --staged --worktree b.txt",
        "git restore --source=HEAD~1 -- b.txt",
        "git clean -fdx",
        "git clean -fd",
        "git clean -f",
        "git clean -fdX",
        "git clean -fd notes",
        "git rm -rf src",
        "git rm -f b.txt",
        "git mv -f src/main.rs a.txt",
        "cd src && git checkout ..",
        "git -C src clean -fdx ..",
        "git checkout -f HEAD~1",
        "git reset --hard && git clean -fdx",
    ] {
        World::new().round_trip(command);
    }
}

#[test]
fn names_that_git_forgets_come_back() {
    let world = World::new();
    world.run("git branch other HEAD~1 && git branch -f feature && git config branch.feature.remote origin && git tag v1 HEAD~1");
    let state = world.git_state();
    for command in [
        "git branch -D feature",
        "git branch -D feature other",
        "git tag -d v1",
        "git tag -f v1 HEAD",
    ] {
        let back = world.round_trip(command);
        assert!(back.references > 0, "{command}");
        assert_eq!(world.git_state(), state);
    }
    assert_eq!(world.run("git config branch.feature.remote"), "origin\n");

    // Three entries, so that the order shows.
    world.run(
        "git stash && echo 2 >> a.txt && git stash push -m middle && echo 3 >> a.txt && git stash",
    );
    for command in ["git stash drop", "git stash drop stash@{1}", "git stash clear"] {
        let copy = world.does(command).unwrap();
        let back = world.undo(&copy);
        assert!(back.left.is_empty() && back.references > 0, "{command}: {back:?}");
        let list = world.run("git stash list --format=%gs");
        assert_eq!(list.lines().count(), 3, "{command}");
        assert_eq!(list.matches("middle").count(), 1, "{command}");
    }
}

#[test]
fn what_two_commands_lose_together_comes_back() {
    let world = World::new();
    world.round_trip("git stash && git stash drop");
    world.round_trip("git stash push -u -m x; git stash clear");
    world.round_trip("git add -A && git reset --hard");
    world.round_trip("git add notes && git stash -q && git stash drop -q stash@{0}");
}

#[test]
fn a_forced_switch_of_branch_comes_back() {
    let world = World::new();
    world.run("git branch other HEAD~1");
    world.round_trip("git checkout -f other");
    world.round_trip("git switch -f other");
    world.round_trip("git switch --discard-changes --detach other");
}

#[test]
fn a_merge_and_a_rebase_in_progress_come_back() {
    let world = World::new();
    world.run(
        "git reset -q --hard && git checkout -qb side HEAD~1 && echo side > b.txt && git commit -qam side \
         && echo side2 > c.txt && git add c.txt && git commit -qm side2 && git checkout -q main",
    );
    assert!(!world.try_run("git merge side").status.success());
    world.write("a.txt", "work during the merge\n");
    world.round_trip("git merge --abort");
    world.round_trip("git reset --hard");
    world.run("git merge --abort && git checkout -q a.txt && git checkout -q side");
    assert!(!world.try_run("git rebase main").status.success());
    world.write("b.txt", "half solved\n");
    world.round_trip("git rebase --abort");
    assert!(world.run("git status").contains("rebase"), "the rebase goes on");
}

#[test]
fn a_second_working_folder_comes_back() {
    let world = World::new();
    world.run("git worktree add -q ../second -b second && echo work > ../second/a.txt");
    let command = "git worktree remove --force ../second";
    let copy = world.keep_outside(command).unwrap();
    world.run(command);
    assert!(world.undo(&copy).left.is_empty());
    let second = world.home.join("second");
    let status = world.try_run_in(&second, "git status --porcelain && cat a.txt");
    assert_eq!(String::from_utf8_lossy(&status.stdout), " M a.txt\nwork\n");
    // And a command inside one.
    std::fs::write(second.join("b.txt"), "more work").unwrap();
    let copy =
        world.keep_in(&second, "git reset --hard HEAD~1", rv_undo::Budget::default()).unwrap();
    world.try_run_in(&second, "git reset -q --hard HEAD~1");
    let back = world.undo(&copy);
    assert!(back.left.is_empty() && back.git, "{back:?}");
    let status = world.try_run_in(&second, "git status --porcelain");
    assert_eq!(String::from_utf8_lossy(&status.stdout), " M a.txt\n M b.txt\n");
}

/// Undo takes these along, so a person is told first.
#[test]
fn what_was_changed_after_the_command_is_told() {
    let late = |world: &World, name: &str| {
        let file = std::fs::File::options().write(true).open(world.project.join(name)).unwrap();
        let soon = std::time::SystemTime::now() + std::time::Duration::from_secs(60);
        file.set_modified(soon).unwrap();
    };
    let names = |world: &World, copy: &rv_undo::Copy| {
        let all = world.keeper.changed_since(copy).later.into_iter();
        all.map(|one| one.path.strip_prefix(&world.project).unwrap().display().to_string())
            .collect::<Vec<_>>()
    };
    let world = World::new();
    let copy = world.does("rm -rf src && echo gone > a.txt").unwrap();
    assert!(names(&world, &copy).is_empty(), "the command's own work is no news");
    let in_doubt = world.keeper.changed_since(&copy).in_doubt;
    assert!(in_doubt.len() == 1 && in_doubt[0].path.ends_with("a.txt"), "{in_doubt:?}");
    // The disk's clock can be a little behind the one that rv asks.
    let tick = std::time::Duration::from_millis(9);
    let ahead = rv_undo::Copy { at: in_doubt[0].at + tick, ..copy.clone() };
    assert_eq!(world.keeper.changed_since(&ahead).in_doubt, in_doubt);
    world.write("a.txt", "mine\n");
    world.write("src/main.rs", "mine\n");
    // The same as in the copy, and nothing to do with it.
    world.write("src/deep/x.txt", "x\n");
    world.write("src/more.rs", "mine\n");
    for name in ["a.txt", "src/main.rs", "src/deep/x.txt", "src/more.rs"] {
        late(&world, name);
    }
    assert_eq!(names(&world, &copy), ["a.txt", "src/main.rs"]);

    // The undo keeps them, and brings them back when it is undone.
    let back = world.undo(&copy);
    let again = world.keeper.find(&back.replaced.unwrap()).unwrap();
    assert!(names(&world, &again).is_empty(), "{again:?}");
    world.undo(&again);
    assert_eq!(world.read("src/main.rs"), "mine\n");
}

#[test]
fn an_undo_that_takes_files_away_again_counts_them() {
    let world = World::new();
    world.run("mkdir -p old/in && touch old/1 old/2 old/in/3");
    let copy = world.does("rm -rf old").unwrap();
    assert_eq!(copy.new_files(), 0);
    let again = world.keeper.find(&world.undo(&copy).replaced.unwrap()).unwrap();
    assert_eq!((again.new_files(), again.brings_back()), (3, false));
    let copy = world.keep("mkdir -p fresh/in && cp a.txt fresh/in/b.txt");
    assert!(copy.is_none_or(|copy| copy.new_files() == 1));
}
