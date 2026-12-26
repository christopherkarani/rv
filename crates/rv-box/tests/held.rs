//! What a box brought along and rv kept aside, and letting it in later.

#![allow(
    missing_docs,
    unreachable_pub,
    clippy::unwrap_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod common;

use std::os::unix::fs::PermissionsExt as _;
use std::path::Path;

use common::{World, change, git, put, read};
use rv_box::home::{Stands, Waiting, waiting};
use rv_core::Host;
use rv_undo::Keeper;

const HOOK: &str = "#!/bin/sh\nnpx lint-staged\n";

/// The keeper as `rv held` has it: it runs in any folder.
fn keeper(world: &World) -> Keeper {
    Keeper::at(world.home.join(".rv2/undo")).with_home(&world.home)
}

fn paths(all: &[Waiting]) -> Vec<String> {
    all.iter().map(|one| one.held.path.display().to_string()).collect()
}

fn mode(path: &Path) -> u32 {
    path.metadata().unwrap().permissions().mode() & 0o777
}

/// A box that leaves these files behind.
fn boxed(world: &World, files: &[(&str, &str)]) {
    let (copy, _) = world.copy();
    let files: Vec<_> = files.iter().map(|(name, text)| (*name, Some(*text))).collect();
    World::boxed(&copy, &files);
    for (name, _) in files.iter().filter(|(name, _)| name.starts_with(".husky")) {
        let runs = std::fs::Permissions::from_mode(0o755);
        std::fs::set_permissions(copy.work.join(name), runs).unwrap();
    }
    world.land(&copy, &[]);
}

#[test]
fn a_file_can_be_let_in_later_and_taken_back() {
    let world = World::new();
    boxed(&world, &[(".husky/pre-commit", HOOK), ("src/a.ts", "1\n")]);
    let all = waiting(&world.held());
    assert_eq!(paths(&all), [".husky/pre-commit"]);
    let one = &all[0];
    assert_eq!((one.host, &one.project), (Host::Claude, &world.project));
    assert_eq!(one.held.runs.as_deref(), Some("at every commit"));
    assert!(one.can_come() && one.stands() == Stands::Nothing);

    let id = one.let_in(&keeper(&world), "rv held").unwrap();
    assert_eq!(read(&world.project, ".husky/pre-commit"), HOOK);
    assert_eq!(mode(&world.project.join(".husky/pre-commit")), 0o755);
    assert_eq!(waiting(&world.held()), []);
    assert!(!world.held().exists(), "nothing is left of it");

    keeper(&world).put_back(&id).unwrap();
    assert!(!world.project.join(".husky").exists());
    assert_eq!(read(&world.project, "src/a.ts"), "1\n");
}

#[test]
fn the_one_that_it_replaces_comes_back() {
    let world = World::new();
    put(&world.project, ".envrc", "export A=1\n");
    boxed(&world, &[(".envrc", "export A=2\n")]);
    let one = waiting(&world.held()).remove(0);
    assert_eq!(one.stands(), Stands::Other);
    change(&world.project, &[(".envrc", Some("export A=3\n"))]);
    let id = one.let_in(&keeper(&world), "rv held").unwrap();
    assert_eq!(read(&world.project, ".envrc"), "export A=2\n");
    keeper(&world).put_back(&id).unwrap();
    assert_eq!(read(&world.project, ".envrc"), "export A=3\n");
}

#[test]
fn of_a_file_that_two_boxes_brought_only_the_newest_waits() {
    let world = World::new();
    boxed(&world, &[(".husky/pre-commit", "old\n"), (".envrc", "a\n")]);
    boxed(&world, &[(".husky/pre-commit", HOOK)]);
    let all = waiting(&world.held());
    assert_eq!(paths(&all), [".husky/pre-commit", ".envrc"]);
    assert_eq!(std::fs::read_to_string(&all[0].file).unwrap(), HOOK);
    // The older one does not come up in its place.
    all[0].delete().unwrap();
    let left = waiting(&world.held());
    assert_eq!(paths(&left), [".envrc"]);
    left[0].delete().unwrap();
    assert!(!world.held().exists());
    assert!(!world.project.join(".husky").exists() && !world.project.join(".envrc").exists());
}

#[test]
fn a_repository_comes_in_as_a_whole() {
    let world = World::new();
    let (copy, _) = world.copy();
    let inner = copy.work.join("vendor/x");
    std::fs::create_dir_all(&inner).unwrap();
    git(&inner, &["init", "-q", "-b", "main"]);
    put(&inner, "a.txt", "a\n");
    git(&inner, &["add", "-A"]);
    git(&inner, &["commit", "-qm", "one"]);
    world.land(&copy, &[]);
    let all = waiting(&world.held());
    // Its files came home by themselves.
    assert_eq!(paths(&all), ["vendor/x/.git"]);
    let id = all[0].let_in(&keeper(&world), "rv held").unwrap();
    let inner = world.project.join("vendor/x");
    assert_eq!(git(&inner, &["log", "--format=%s"]).trim(), "one");
    keeper(&world).put_back(&id).unwrap();
    assert!(!inner.join(".git").exists());
}

#[test]
fn nothing_is_written_through_a_link_or_into_a_project_that_is_gone() {
    let world = World::new();
    boxed(&world, &[(".husky/pre-commit", HOOK)]);
    let one = waiting(&world.held()).remove(0);
    let elsewhere = world.home.join("elsewhere");
    std::fs::create_dir(&elsewhere).unwrap();
    std::os::unix::fs::symlink(&elsewhere, world.project.join(".husky")).unwrap();
    assert!(one.let_in(&keeper(&world), "rv held").is_err());
    assert_eq!(std::fs::read_dir(&elsewhere).unwrap().count(), 0);
    assert!(one.file.exists(), "it still waits");

    std::fs::rename(&world.project, world.home.join("moved")).unwrap();
    assert_eq!(one.stands(), Stands::NoProject);
    assert!(one.let_in(&keeper(&world), "rv held").is_err());
    assert_eq!(paths(&waiting(&world.held())), [".husky/pre-commit"]);
}

/// The person's key stands in the file that waits, as it would have come home.
#[test]
fn a_file_that_waits_has_the_key_and_not_the_stand_in() {
    let world = World::new();
    let key = ["sk_live_", "4eC39HqLyjWDarjtT1zdp7dc"].concat();
    put(&world.project, ".envrc", format!("export STRIPE_SECRET_KEY={key}\n"));
    let (copy, _) = world.copy();
    let inside = read(&copy.work, ".envrc");
    assert!(!inside.contains(&key), "{inside}");
    World::boxed(&copy, &[(".envrc", Some(&format!("{inside}export PORT=3000\n")))]);
    world.land(&copy, &[]);
    let one = waiting(&world.held()).remove(0);
    assert!(!one.held.has_stand_in);
    one.let_in(&keeper(&world), "rv held").unwrap();
    let text = format!("export STRIPE_SECRET_KEY={key}\nexport PORT=3000\n");
    assert_eq!(read(&world.project, ".envrc"), text);
}

#[test]
fn what_cannot_come_home_at_all_only_waits() {
    let world = World::new();
    let (copy, _) = world.copy();
    std::os::unix::fs::symlink("/etc", copy.work.join("out")).unwrap();
    world.land(&copy, &[]);
    let one = waiting(&world.held()).remove(0);
    assert!(!one.can_come(), "{one:?}");
    assert!(one.let_in(&keeper(&world), "rv held").is_err());
    assert!(!world.project.join("out").exists());
}
