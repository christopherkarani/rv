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
        "sed -i s/edited/changed/ a.txt b.txt",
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
