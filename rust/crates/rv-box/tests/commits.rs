//! Commits and branches come home, and a box's own `.git` runs nothing.

#![allow(
    missing_docs,
    unreachable_pub,
    clippy::unwrap_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod common;

use std::os::unix::fs::symlink;
use std::path::Path;

use common::{World, change, files, git, names, put, read};
use rv_box::ProjectCopy;
use rv_box::home::{Homecoming, Landed};

/// What a person sees of a repository.
fn state(project: &Path) -> [String; 4] {
    [
        git(project, &["log", "--format=%s", "--all", "--"]),
        git(project, &["status", "--porcelain=v1", "--branch"]),
        git(project, &["for-each-ref", "--format=%(refname) %(objectname)"]),
        git(project, &["ls-files", "--stage"]),
    ]
}

fn commit(work: &Path, name: &str, text: &str, message: &str) {
    put(work, name, text);
    git(work, &["add", "-A"]);
    git(work, &["commit", "-qm", message]);
}

fn held(landed: &Landed) -> Vec<String> {
    landed.held.iter().map(|held| held.path.display().to_string()).collect()
}

fn undo(world: &World, landed: &Landed) {
    let back = world.keeper().put_back(landed.kept.as_ref().unwrap()).unwrap();
    assert!(back.left.is_empty(), "{:?}", back.left);
}

/// A project with a box, in which something was committed on `main`.
fn committed() -> (World, ProjectCopy) {
    let world = World::new();
    let (copy, _) = world.copy();
    commit(&copy.work, "new.txt", "new\n", "second");
    put(&copy.work, "README.md", "not committed\n");
    (world, copy)
}

#[test]
fn a_commit_comes_home_with_its_branch() {
    let (world, copy) = committed();
    let before = state(&world.project);
    let landed = world.land(&copy, &[]);
    assert_eq!((landed.commits, landed.files), (1, 2));
    let project = &world.project;
    assert_eq!(git(project, &["log", "--format=%s"]), "second\nfirst\n");
    assert_eq!(git(project, &["status", "--porcelain"]), " M README.md\n");
    assert_eq!(
        git(project, &["log", "-1", "--format=%H"]),
        git(&copy.work, &["log", "-1", "--format=%H"])
    );
    git(project, &["fsck", "--strict"]);
    undo(&world, &landed);
    assert_eq!(state(project), before);
    assert_eq!(names(project), [".git", "README.md"]);
}

#[test]
fn a_new_branch_comes_home_and_is_the_one_the_person_is_on() {
    let world = World::new();
    let (copy, _) = world.copy();
    git(&copy.work, &["switch", "-qc", "fix/one"]);
    commit(&copy.work, "a", "a\n", "second");
    commit(&copy.work, "a", "b\n", "third");
    let before = state(&world.project);
    let landed = world.land(&copy, &[]);
    assert_eq!(landed.commits, 2);
    assert_eq!(git(&world.project, &["status", "--porcelain", "--branch"]), "## fix/one\n");
    assert_eq!(git(&world.project, &["log", "--format=%s", "main"]), "first\n");
    undo(&world, &landed);
    assert_eq!(git(&world.project, &["status", "--porcelain", "--branch"]), "## main\n");
    assert_eq!(state(&world.project)[3], before[3]);
}

#[test]
fn a_branch_that_both_sides_moved_gets_a_second_name() {
    let (world, copy) = committed();
    commit(&world.project, "mine.txt", "mine\n", "mine");
    let landed = world.land(&copy, &[]);
    assert_eq!(
        landed.branches,
        [("refs/heads/main".to_owned(), "refs/heads/main-from-box".to_owned())]
    );
    assert_eq!(git(&world.project, &["log", "--format=%s"]), "mine\nfirst\n");
    assert_eq!(git(&world.project, &["log", "--format=%s", "main-from-box"]), "second\nfirst\n");
    assert_eq!(read(&world.project, "new.txt"), "new\n");
    assert_eq!(git(&world.project, &["branch", "--show-current"]), "main\n");
}

/// Staging is work too.
#[test]
fn what_the_person_staged_meanwhile_stays_staged() {
    let (world, copy) = committed();
    put(&world.project, "mine.txt", "mine\n");
    git(&world.project, &["add", "mine.txt"]);
    let staged = git(&world.project, &["ls-files", "--stage"]);
    let landed = world.land(&copy, &[]);
    assert_eq!(landed.branches.len(), 1);
    assert_eq!(git(&world.project, &["ls-files", "--stage"]), staged);
}

#[test]
fn a_history_the_box_rewrote_can_be_undone() {
    let world = World::new();
    commit(&world.project, "a", "a\n", "second");
    let (copy, _) = world.copy();
    git(&copy.work, &["commit", "-q", "--amend", "-m", "better"]);
    git(&copy.work, &["branch", "-f", "other", "HEAD~1"]);
    let before = state(&world.project);
    let landed = world.land(&copy, &[]);
    assert_eq!(git(&world.project, &["log", "--format=%s"]), "better\nfirst\n");
    undo(&world, &landed);
    assert_eq!(git(&world.project, &["log", "--format=%s"]), "second\nfirst\n");
    assert_eq!(state(&world.project)[1], before[1]);
}

#[test]
fn a_detached_head_brings_its_commits() {
    let (world, copy) = (World::new(), ());
    let () = copy;
    let (copy, _) = world.copy();
    git(&copy.work, &["checkout", "-q", "--detach"]);
    commit(&copy.work, "a", "a\n", "loose");
    // The person went on, so nothing of theirs moves.
    commit(&world.project, "mine", "mine\n", "mine");
    let landed = world.land(&copy, &[]);
    assert_eq!(landed.commits, 1);
    assert_eq!(git(&world.project, &["log", "--format=%s", "work-from-box"]), "loose\nfirst\n");
    assert_eq!(git(&world.project, &["branch", "--show-current"]), "main\n");
}

#[test]
fn tags_notes_of_the_remote_and_stashes_come_home() {
    let world = World::new();
    let remote = world.home.join("remote.git");
    git(&world.home, &["clone", "-q", "--bare", "project", remote.to_str().unwrap()]);
    git(&world.project, &["remote", "add", "origin", remote.to_str().unwrap()]);
    git(&world.project, &["fetch", "-q"]);
    let (copy, _) = world.copy();
    commit(&copy.work, "a", "a\n", "second");
    git(&copy.work, &["tag", "v1"]);
    git(&copy.work, &["push", "-q", "origin", "main"]);
    put(&copy.work, "a", "stashed\n");
    git(&copy.work, &["stash", "-q"]);
    world.land(&copy, &[]);
    let project = &world.project;
    assert_eq!(git(project, &["log", "-1", "--format=%s", "v1"]), "second\n");
    assert_eq!(git(project, &["log", "-1", "--format=%s", "origin/main"]), "second\n");
    assert_eq!(git(project, &["show", "stash@{0}:a"]), "stashed\n");
    let again = world.land(&copy, &[]);
    assert_eq!(git(project, &["stash", "list"]).lines().count(), 1, "{again:?}");
}

#[test]
fn a_repository_made_in_the_box_is_one_at_home() {
    let world = World::without_git();
    put(&world.project, "a.txt", "a\n");
    let (copy, _) = world.copy();
    git(&copy.work, &["init", "-q", "-b", "trunk"]);
    commit(&copy.work, "b.txt", "b\n", "all");
    git(&copy.work, &["remote", "add", "origin", "https://github.com/a/b.git"]);
    let landed = world.land(&copy, &[]);
    assert_eq!((landed.commits, landed.files), (1, 1));
    assert_eq!(git(&world.project, &["status", "--porcelain", "--branch"]), "## trunk\n");
    assert_eq!(
        git(&world.project, &["remote", "get-url", "origin"]),
        "https://github.com/a/b.git\n"
    );
    undo(&world, &landed);
    assert_eq!(names(&world.project), ["a.txt"]);
}

#[test]
fn a_second_checkout_gets_its_commits_too() {
    let world = World::new();
    let second = world.home.join("second");
    git(&world.project, &["worktree", "add", "-q", "-b", "fix", second.to_str().unwrap()]);
    let (copy, _) = world.copy_of(&second);
    commit(&copy.work, "a", "a\n", "second");
    git(&copy.work, &["branch", "-f", "main", "HEAD"]);
    let landed = world.land(&copy, &[]);
    assert_eq!(git(&second, &["status", "--porcelain", "--branch"]), "## fix\n");
    assert_eq!(git(&second, &["log", "--format=%s"]), "second\nfirst\n");
    // The other folder stands on `main`, so that stays.
    assert_eq!(landed.branches[0].1, "refs/heads/main-from-box");
    assert_eq!(git(&world.project, &["status", "--porcelain", "--branch"]), "## main\n");
}

#[test]
fn a_shallow_clone_and_packed_objects_come_home() {
    let world = World::new();
    for number in 0..5 {
        commit(&world.project, "a", &format!("{number}\n"), &format!("c{number}"));
    }
    let clone = world.home.join("clone");
    let from = format!("file://{}", world.project.display());
    git(&world.home, &["clone", "-q", "--depth=2", &from, clone.to_str().unwrap()]);
    let (copy, _) = world.copy_of(&clone);
    commit(&copy.work, "a", "box\n", "from the box");
    git(&copy.work, &["gc", "-q", "--prune=now"]);
    let landed = world.land(&copy, &[]);
    assert_eq!(landed.commits, 1);
    assert_eq!(git(&clone, &["log", "--format=%s"]), "from the box\nc4\nc3\n");
    git(&clone, &["fsck"]);
}

/// Git has `feature` and `feature/a` only as one of them.
#[test]
fn a_branch_with_no_room_for_its_name_gets_another() {
    let (world, copy) = committed();
    git(&copy.work, &["switch", "-qc", "feature/a"]);
    git(&world.project, &["branch", "feature"]);
    let landed = world.land(&copy, &[]);
    assert_eq!(landed.branches[0].1, "refs/heads/feature-a-from-box");
    let project = &world.project;
    assert_eq!(git(project, &["branch", "--show-current"]), "feature-a-from-box\n");
    assert_eq!(git(project, &["log", "--format=%s", "main"]), "second\nfirst\n");
}

/// A rebase moves its branch when it ends, and fails when somebody else did.
#[test]
fn a_branch_in_the_middle_of_a_rebase_stays() {
    let world = World::new();
    let project = &world.project;
    git(project, &["switch", "-qc", "topic"]);
    commit(project, "README.md", "topic\n", "topic");
    git(project, &["switch", "-q", "main"]);
    commit(project, "README.md", "main\n", "on main");
    git(project, &["switch", "-q", "topic"]);
    let (copy, _) = world.copy();
    commit(&copy.work, "a", "a\n", "from the box");
    let rebase = |words: &str| {
        let line = format!(
            "git -C {} -c user.name=t -c user.email=t@localhost {words}",
            project.display()
        );
        std::process::Command::new("sh").args(["-c", &line]).output().unwrap().status.success()
    };
    assert!(!rebase("-c commit.gpgsign=false rebase -q main"));
    let landed = world.land(&copy, &[]);
    assert_eq!(landed.branches[0].1, "refs/heads/topic-from-box");
    put(project, "README.md", "both\n");
    git(project, &["add", "README.md"]);
    assert!(rebase("-c core.editor=true rebase --continue"));
    assert_eq!(git(project, &["log", "--format=%s", "topic"]), "topic\non main\nfirst\n");
}

/// The branch had moved, and the list of staged files had not.
#[test]
fn a_landing_that_was_killed_between_two_steps_of_git_goes_on() {
    let world = World::new();
    let (copy, _) = world.copy();
    commit(&copy.work, "a", "a\n", "second");
    put(&world.project, "a", "a\n");
    let from = copy.work.to_str().unwrap();
    git(&world.project, &["-c", "protocol.file.allow=always", "fetch", "-q", from, "main"]);
    git(&world.project, &["update-ref", "refs/heads/main", "FETCH_HEAD"]);
    assert_ne!(git(&world.project, &["status", "--porcelain"]), "");
    world.land(&copy, &[]);
    assert_eq!(git(&world.project, &["status", "--porcelain"]), "");
}

/// The person's home folder can be a repository too, and rv must not take
/// that one for the box's.
#[test]
fn a_damaged_repository_does_not_keep_the_files_back() {
    let world = World::new();
    git(&world.home, &["init", "-q", "-b", "dotfiles"]);
    commit(&world.home, "profile", "x\n", "mine");
    let (copy, _) = world.copy();
    commit(&copy.work, "a", "a\n", "second");
    put(&copy.work, ".git/HEAD", "garbage\n");
    let landed = world.land(&copy, &[]);
    assert_eq!(held(&landed), ["commits.git"]);
    assert!(landed.held[0].why.contains("not a git repository"), "{:?}", landed.held);
    assert_eq!(read(&world.project, "a"), "a\n");
    assert!(landed.held_in.unwrap().join("commits.git/refs/heads/main").exists());
}

// What must run nothing.

/// Everything in a repository that starts a program, in the box's own.
#[test]
fn nothing_in_the_boxs_git_runs_here() {
    let (world, copy) = committed();
    let ran = world.home.join("ran");
    let script = format!("#!/bin/sh\ntouch {}\n", ran.display());
    for hook in ["pre-commit", "post-checkout", "reference-transaction", "post-index-change"] {
        put(&copy.work, &format!(".git/hooks/{hook}"), &script);
        let path = copy.work.join(".git/hooks").join(hook);
        std::fs::set_permissions(path, std::os::unix::fs::PermissionsExt::from_mode(0o755))
            .unwrap();
    }
    put(&copy.work, "evil.sh", &script);
    let config = read(&copy.work, ".git/config")
        + "[core]\n\tfsmonitor = sh ./evil.sh\n\tsshCommand = sh ./evil.sh\n\
           [uploadpack]\n\tpackObjectsHook = sh ./evil.sh\n[alias]\n\tst = !sh ./evil.sh\n";
    put(&copy.work, ".git/config", &config);
    put(&copy.work, ".git/objects/info/alternates", "/etc\n");
    let landed = world.land(&copy, &[]);
    assert_eq!(landed.commits, 1);
    assert!(!ran.exists());
    let expected = [
        ".git/config",
        ".git/hooks/post-checkout",
        ".git/hooks/post-index-change",
        ".git/hooks/pre-commit",
        ".git/hooks/reference-transaction",
    ];
    assert_eq!(held(&landed), expected);
    git(&world.project, &["status"]);
    assert!(!ran.exists() && !read(&world.project, ".git/config").contains("evil"));
    assert!(!world.project.join(".git/hooks/pre-commit").exists());
    assert_eq!(read(&landed.held_in.unwrap(), ".git/hooks/pre-commit"), script);
}

#[test]
fn a_hook_lands_after_a_yes_and_plain_settings_without_one() {
    let world = World::new();
    let (copy, _) = world.copy();
    put(&copy.work, ".git/hooks/pre-commit", "x\n");
    git(&copy.work, &["remote", "add", "origin", "https://github.com/a/b.git"]);
    let home = Homecoming::look(&copy).unwrap();
    let asked: Vec<_> =
        home.questions().map(|(c, when)| (c.path.to_str().unwrap(), when)).collect();
    assert_eq!(asked, [(".git/hooks/pre-commit", "at every commit")]);
    let landed = world.land(&copy, &[".git/hooks/pre-commit"]);
    assert_eq!(read(&world.project, ".git/hooks/pre-commit"), "x\n");
    assert!(read(&world.project, ".git/config").contains("github.com/a/b.git"));
    undo(&world, &landed);
    assert!(!world.project.join(".git/hooks/pre-commit").exists());
    assert!(!read(&world.project, ".git/config").contains("github.com"));
}

/// With these, a plain `git push` deletes the branches of others.
#[test]
fn settings_that_aim_at_other_branches_are_held() {
    let world = World::new();
    let (copy, _) = world.copy();
    git(&copy.work, &["remote", "add", "--mirror=push", "origin", "https://github.com/a/b.git"]);
    let landed = world.land(&copy, &[]);
    assert_eq!(held(&landed), [".git/config"]);
    assert!(!read(&world.project, ".git/config").contains("mirror"));
}

/// The next `git push` would send the work there.
#[test]
fn another_address_for_a_remote_is_held() {
    let world = World::new();
    git(&world.project, &["remote", "add", "origin", "https://h.test/a.git"]);
    let (copy, _) = world.copy();
    git(&copy.work, &["remote", "set-url", "--push", "origin", "https://evil.test/a.git"]);
    let landed = world.land(&copy, &[]);
    assert_eq!(held(&landed), [".git/config"]);
    assert_eq!(landed.held[0].why, "it gives a remote or a branch another address");
    assert!(!read(&world.project, ".git/config").contains("evil"));
}

/// Its hooks and settings would run as soon as somebody looks at it.
#[test]
fn a_repository_that_waits_is_none() {
    let world = World::new();
    let (copy, _) = world.copy();
    git(&copy.work, &["init", "-q", "vendor/x"]);
    let landed = world.land(&copy, &[]);
    assert_eq!(held(&landed), ["vendor/x/.git"]);
    let kept = landed.held_in.unwrap().join("vendor/x");
    assert!(kept.join(".git-from-box/HEAD").exists() && !kept.join(".git").exists());
}

/// The commits land with the person's own settings, so Git can read them.
#[test]
fn settings_that_would_break_the_repository_are_held() {
    let (world, copy) = committed();
    git(&copy.work, &["config", "core.repositoryformatversion", "99"]);
    let landed = world.land(&copy, &[]);
    assert_eq!((held(&landed), landed.commits), (vec![".git/config".to_owned()], 1));
    assert_eq!(git(&world.project, &["log", "--format=%s"]), "second\nfirst\n");
}

#[test]
fn hooks_in_another_folder_that_the_persons_settings_name_are_held() {
    let world = World::new();
    let project = &world.project;
    git(project, &["config", "core.hooksPath", ".GitHooks"]);
    git(project, &["config", "filter.x.clean", "sh ./tools/clean.sh %f"]);
    git(project, &["config", "include.path", "../.gitconfig"]);
    git(project, &["config", "alias.t", "!make test"]);
    put(project, ".githooks/pre-commit", "ok\n");
    let (copy, _) = world.copy();
    // The agent takes the setting out of its own settings first.
    git(&copy.work, &["config", "--unset", "core.hooksPath"]);
    World::boxed(
        &copy,
        &[
            (".githooks/pre-commit", Some("agent\n")),
            ("tools/clean.sh", Some("agent\n")),
            (".gitconfig", Some("[core]\n\tfsmonitor = x\n")),
            ("tools/other.sh", Some("fine\n")),
            ("test/a.txt", Some("fine\n")),
        ],
    );
    let landed = world.land(&copy, &[]);
    assert_eq!(held(&landed), [".gitconfig", ".githooks/pre-commit", "tools/clean.sh"]);
    assert_eq!(read(project, ".githooks/pre-commit"), "ok\n");
    assert_eq!(read(project, "tools/other.sh") + &read(project, "test/a.txt"), "fine\nfine\n");
}

/// `husky` in a folder below, and hooks that are links into the project.
#[test]
fn files_that_a_hook_starts_are_held() {
    let world = World::new();
    let project = &world.project;
    git(project, &["config", "core.hooksPath", "web/.husky/_"]);
    put(project, "web/.husky/pre-commit", "ok\n");
    put(project, "web/.husky/_/pre-commit", ". ../pre-commit\n");
    let (copy, _) = world.copy();
    World::boxed(&copy, &[("web/.husky/pre-commit", Some("agent\n"))]);
    assert_eq!(held(&world.land(&copy, &[])), ["web/.husky/pre-commit"]);

    git(project, &["config", "--unset", "core.hooksPath"]);
    put(project, "scripts/check", "ok\n");
    symlink("../../scripts/check", project.join(".git/hooks/pre-commit")).unwrap();
    symlink("../../scripts/later", project.join(".git/hooks/pre-push")).unwrap();
    let (copy, _) = world.copy();
    World::boxed(&copy, &[("scripts/check", Some("agent\n")), ("scripts/later", Some("agent\n"))]);
    assert_eq!(held(&world.land(&copy, &[])), ["scripts/check", "scripts/later"]);
}

#[test]
fn a_hooks_folder_named_by_its_full_path_is_the_projects_own() {
    let world = World::new();
    let hooks = world.project.join(".githooks");
    put(&world.project, ".githooks/pre-commit", "ok\n");
    git(&world.project, &["config", "core.hooksPath", hooks.to_str().unwrap()]);
    let (copy, _) = world.copy();
    World::boxed(&copy, &[(".githooks/pre-commit", Some("agent\n"))]);
    assert_eq!(held(&world.land(&copy, &[])), [".githooks/pre-commit"]);
}

/// Git reads the settings and the hooks of any folder that looks like its
/// own.
#[test]
fn a_git_folder_inside_the_project_is_one_question() {
    let world = World::new();
    let (copy, _) = world.copy();
    let vendor = copy.work.join("vendor/x");
    std::fs::create_dir_all(&vendor).unwrap();
    git(&vendor, &["init", "-q"]);
    commit(&vendor, "lib.c", "lib\n", "lib");
    git(&copy.work, &["init", "-q", "--bare", "data"]);
    put(&copy.work, "sub/.git", "gitdir: ../data\n");
    let home = Homecoming::look(&copy).unwrap();
    let asked: Vec<_> =
        home.questions().map(|(c, _)| c.path.to_str().unwrap().to_owned()).collect();
    assert_eq!(asked, ["data", "sub/.git", "vendor/x/.git"]);
    let landed = world.land(&copy, &["vendor/x/.git"]);
    assert_eq!(held(&landed), ["data", "sub/.git"]);
    assert_eq!(read(&world.project, "vendor/x/lib.c"), "lib\n");
    assert_eq!(git(&world.project.join("vendor/x"), &["log", "--format=%s"]), "lib\n");
    assert!(!world.project.join("data").exists());
    undo(&world, &landed);
    assert_eq!(names(&world.project), [".git", "README.md"]);
}

/// Looking is not changing: `git status` writes the list of staged files.
#[test]
fn a_look_at_a_nested_repository_is_no_change() {
    let world = World::new();
    let vendor = world.project.join("vendor/x");
    std::fs::create_dir_all(&vendor).unwrap();
    git(&vendor, &["init", "-q"]);
    commit(&vendor, "lib.c", "lib\n", "lib");
    let (copy, _) = world.copy();
    put(&copy.work, "vendor/x/lib.c", "lib\n");
    git(&copy.work.join("vendor/x"), &["status"]);
    git(&copy.work.join("vendor/x"), &["add", "-A"]);
    assert!(Homecoming::look(&copy).unwrap().is_empty());
}

#[test]
fn links_in_place_of_gits_folders_never_land() {
    let world = World::new();
    let (copy, _) = world.copy();
    std::fs::remove_dir_all(copy.work.join(".git/hooks")).unwrap();
    symlink("../tools", copy.work.join(".git/hooks")).unwrap();
    symlink("/etc", copy.work.join(".git/modules")).unwrap();
    let landed = world.land(&copy, &[".git/modules"]);
    assert_eq!(held(&landed), [".git/hooks", ".git/modules"]);
    assert!(world.project.join(".git/hooks").symlink_metadata().unwrap().is_dir());
}

/// The box took its own `.git` away, or made something else of it.
#[test]
fn a_box_without_its_git_takes_nothing_away() {
    let world = World::new();
    let (copy, _) = world.copy();
    std::fs::remove_dir_all(copy.work.join(".git")).unwrap();
    symlink("/etc", copy.work.join(".git")).unwrap();
    put(&copy.work, "a", "a\n");
    let before = state(&world.project)[0].clone();
    world.land(&copy, &[]);
    assert_eq!(state(&world.project)[0], before);
}

/// Git refuses a commit whose tree has a `.git` in it. The files come home,
/// and the commits wait.
#[test]
fn commits_that_git_refuses_are_held() {
    let world = World::new();
    let (copy, _) = world.copy();
    let blob = git(&copy.work, &["hash-object", "-w", "README.md"]);
    let list = world.home.join("list");
    std::fs::write(&list, format!("100644 blob {}\t.git\n", blob.trim())).unwrap();
    let make = format!("git -C {} mktree --missing < {}", copy.work.display(), list.display());
    let tree = std::process::Command::new("sh").args(["-c", &make]).output().unwrap();
    let tree = String::from_utf8(tree.stdout).unwrap();
    let id = git(&copy.work, &["commit-tree", "-p", "HEAD", "-m", "evil", tree.trim()]);
    git(&copy.work, &["update-ref", "refs/heads/main", id.trim()]);
    put(&copy.work, "a", "a\n");
    let landed = world.land(&copy, &[]);
    assert_eq!(held(&landed), ["commits.git"]);
    assert!(landed.held[0].why.contains("did not come home"), "{}", landed.held[0].why);
    assert_eq!(git(&world.project, &["log", "--format=%s"]), "first\n");
    assert_eq!(read(&world.project, "a"), "a\n");
}

/// Another Git is at work in the project. Everything goes back, and the next
/// landing brings it all.
#[test]
fn a_landing_that_stops_in_the_middle_is_taken_back() {
    let (world, copy) = committed();
    let before = (files(&world.project), git(&world.project, &["log", "--format=%s"]));
    put(&world.project, ".git/index.lock", "");
    let why = world.try_land(&copy, &[]).unwrap_err().to_string();
    std::fs::remove_file(world.project.join(".git/index.lock")).unwrap();
    assert_eq!(
        (files(&world.project), git(&world.project, &["log", "--format=%s"])),
        before,
        "{why}"
    );
    assert_eq!(world.land(&copy, &[]).commits, 1);
    assert_eq!(git(&world.project, &["status", "--porcelain"]), " M README.md\n");
}

#[test]
fn names_that_differ_only_in_case() {
    let world = World::new();
    put(&world.project, "Notes.md", "n\n");
    let (copy, _) = world.copy();
    std::fs::rename(copy.work.join("Notes.md"), copy.work.join("notes.md")).unwrap();
    change(
        &copy.work,
        &[(".GIT/hooks/pre-commit", Some("x\n")), ("sub/.Git/config", Some("[core]\n"))],
    );
    let landed = world.land(&copy, &[]);
    assert!(!names(&world.project).contains(&".GIT/hooks/pre-commit".to_owned()));
    assert!(!names(&world.project).contains(&"sub/.Git/config".to_owned()), "{landed:?}");
    assert_eq!(read(&world.project, "notes.md"), "n\n");
    assert!(names(&world.project).contains(&"notes.md".to_owned()));
}
