use std::os::unix::fs::{MetadataExt as _, symlink};

use jiff::Timestamp;

use super::*;
use crate::ProjectCopy;
use crate::run::Record;

fn world() -> (tempfile::TempDir, Paths) {
    let home = tempfile::tempdir().unwrap();
    let home_path = home.path().canonicalize().unwrap();
    let paths = Paths::at(home_path.join(".rv"), &home_path);
    (home, paths)
}

const SIGN_IN: &str = ".claude/.credentials.json";

fn put(path: &Path, text: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
}

fn inode(path: &Path) -> u64 {
    path.symlink_metadata().unwrap().ino()
}

/// What an agent does when it renews its sign-in: a new file in place of the
/// old one.
fn renew(home: &Path, text: &str) {
    std::thread::sleep(std::time::Duration::from_millis(20));
    let half = home.join(".claude/new");
    std::fs::write(&half, text).unwrap();
    std::fs::rename(&half, home.join(SIGN_IN)).unwrap();
}

/// One look at the sign-in of a home whose box runs.
fn keep(paths: &Paths, home: &Path) {
    let _ = SignIns::of(paths, Host::Claude, home);
}

#[test]
fn each_project_has_a_home_of_its_own() {
    let (_home, paths) = world();
    let shop = home(&paths, Host::Claude, Path::new("/Users/a/shop")).unwrap().home;
    let site = home(&paths, Host::Claude, Path::new("/Users/a/site")).unwrap().home;
    let other_shop = home(&paths, Host::Claude, Path::new("/Users/b/shop")).unwrap().home;
    assert_ne!(shop, site);
    assert_ne!(shop, other_shop);
    put(&shop.join(".claude/projects/-work/chat.jsonl"), "mine");
    assert_eq!(home(&paths, Host::Claude, Path::new("/Users/a/shop")).unwrap().home, shop);
    assert!(shop.join(".claude/projects/-work/chat.jsonl").exists());
    assert!(!site.join(".claude/projects").exists());
    assert!(shop.join(".rv/bin/rv").exists());
    // Another agent in the same project has another.
    let pi = home(&paths, Host::Pi, Path::new("/Users/a/shop")).unwrap().home;
    assert_ne!(pi, shop);
}

#[test]
fn a_name_is_plain_and_one_for_each_path() {
    assert!(name(Path::new("/a/my shop:1,2")).starts_with("my-shop-1-2-"));
    assert_ne!(name(Path::new("/a/shop")), name(Path::new("/b/shop")));
    assert_eq!(name(Path::new("/")).len(), 12);
    let long = name(Path::new(&format!("/{}", "x".repeat(200))));
    assert!(long.len() <= 24 + 13, "{long}");
}

#[test]
fn a_new_home_gets_a_copy_of_the_programs_installed_first() {
    let (_home, paths) = world();
    let first = home(&paths, Host::Claude, Path::new("/shop")).unwrap();
    assert!(first.fills_programs);
    let program = first.home.join(".local/lib/node_modules/claude/cli.js");
    put(&program, "the agent");
    std::fs::create_dir_all(first.home.join(".local/bin")).unwrap();
    symlink("../lib/node_modules/claude/cli.js", first.home.join(".local/bin/claude")).unwrap();
    // Nothing a box keeps elsewhere comes along.
    put(&first.home.join(".claude/projects/-work/chat.jsonl"), "mine");
    keep_programs(&paths, Host::Claude, &first.home).unwrap();

    let second = home(&paths, Host::Claude, Path::new("/site")).unwrap();
    assert!(!second.fills_programs);
    let copied = second.home.join(".local/lib/node_modules/claude/cli.js");
    assert_eq!(std::fs::read_to_string(&copied).unwrap(), "the agent");
    let link = std::fs::read_link(second.home.join(".local/bin/claude")).unwrap();
    assert_eq!(link, Path::new("../lib/node_modules/claude/cli.js"));
    assert!(!second.home.join(".claude/projects").exists());
    // A copy: what one project's box changes stays in that project.
    std::fs::write(&copied, "changed").unwrap();
    let third = home(&paths, Host::Claude, Path::new("/blog")).unwrap();
    let theirs = third.home.join(".local/lib/node_modules/claude/cli.js");
    assert_eq!(std::fs::read_to_string(theirs).unwrap(), "the agent");
    assert_eq!(std::fs::read_to_string(&program).unwrap(), "the agent");
}

#[test]
fn programs_come_out_of_a_home_without_following_a_link() {
    let (home_folder, paths) = world();
    let secret = home_folder.path().join("outside");
    put(&secret.join("private.txt"), "mine");
    let made = home(&paths, Host::Claude, Path::new("/shop")).unwrap();
    put(&made.home.join(".local/bin/claude"), "the agent");
    symlink(&secret, made.home.join(".local/lib")).unwrap();
    symlink(&secret, made.home.join(".local/bin/away")).unwrap();
    keep_programs(&paths, Host::Claude, &made.home).unwrap();
    let kept = programs(&paths, Host::Claude);
    assert!(!kept.join(".local/lib").exists());
    assert!(kept.join(".local/bin/away").symlink_metadata().unwrap().is_symlink());
    assert_eq!(std::fs::read_to_string(secret.join("private.txt")).unwrap(), "mine");
}

#[test]
fn one_sign_in_covers_every_project_and_stays_new() {
    let (_home, paths) = world();
    let shop = home(&paths, Host::Claude, Path::new("/shop")).unwrap().home;
    let site = home(&paths, Host::Claude, Path::new("/site")).unwrap().home;
    put(&shop.join(SIGN_IN), "first");
    keep(&paths, &shop);
    share_sign_ins(&paths, Host::Claude, &site).unwrap();
    assert_eq!(inode(&site.join(SIGN_IN)), inode(&shop.join(SIGN_IN)));

    // Renewed in one box: the others get the new one as they go on.
    renew(&site, "renewed");
    keep(&paths, &site);
    keep(&paths, &shop);
    assert_eq!(std::fs::read_to_string(shop.join(SIGN_IN)).unwrap(), "renewed");
    assert_eq!(inode(&site.join(SIGN_IN)), inode(&shop.join(SIGN_IN)));

    // A box that ended without a word: the next start finds its newer one.
    renew(&shop, "newest");
    let blog = home(&paths, Host::Claude, Path::new("/blog")).unwrap().home;
    share_sign_ins(&paths, Host::Claude, &blog).unwrap();
    assert_eq!(std::fs::read_to_string(blog.join(SIGN_IN)).unwrap(), "newest");
}

#[test]
fn signing_out_in_one_box_holds_for_every_project() {
    let (_home, paths) = world();
    let of = |project: &str| home(&paths, Host::Claude, Path::new(project)).unwrap().home;
    let (shop, site, closed) = (of("/shop"), of("/site"), of("/closed"));
    // Its box ended before the sign-in was renewed.
    put(&closed.join(SIGN_IN), "old");
    share_sign_ins(&paths, Host::Claude, &shop).unwrap();
    renew(&shop, "renewed");
    let mut in_shop = SignIns::of(&paths, Host::Claude, &shop);
    let mut in_site = SignIns::of(&paths, Host::Claude, &site);
    assert_eq!(std::fs::read_to_string(site.join(SIGN_IN)).unwrap(), "renewed");
    assert_eq!(std::fs::read_to_string(closed.join(SIGN_IN)).unwrap(), "old");

    // An agent may take the old one away before it writes the new one.
    std::fs::remove_file(shop.join(SIGN_IN)).unwrap();
    in_shop.keep(false);
    in_site.keep(false);
    assert!(site.join(SIGN_IN).exists() && !shop.join(SIGN_IN).exists());
    renew(&shop, "again");
    in_shop.keep(false);
    in_site.keep(false);
    assert_eq!(std::fs::read_to_string(site.join(SIGN_IN)).unwrap(), "again");

    std::fs::remove_file(shop.join(SIGN_IN)).unwrap();
    in_shop.keep(false);
    in_shop.keep(false);
    in_site.keep(false);
    let is_out = || {
        let next = of("/next");
        share_sign_ins(&paths, Host::Claude, &next).unwrap();
        [&shop, &site, &closed, &next].iter().all(|home| !home.join(SIGN_IN).exists())
    };
    assert!(is_out());

    // Signing in again reaches the box that is open, and one that signs out
    // as its last act is heard too.
    put(&site.join(SIGN_IN), "another account");
    in_site.keep(false);
    in_shop.keep(false);
    assert_eq!(std::fs::read_to_string(shop.join(SIGN_IN)).unwrap(), "another account");
    std::fs::remove_file(shop.join(SIGN_IN)).unwrap();
    in_shop.keep(true);
    assert!(is_out());
}

#[test]
fn a_home_that_cannot_take_the_sign_in_signs_nobody_out() {
    let (home_folder, paths) = world();
    let of = |project: &str| home(&paths, Host::Claude, Path::new(project)).unwrap().home;
    let (shop, site) = (of("/shop"), of("/site"));
    put(&shop.join(SIGN_IN), "signed in");
    keep(&paths, &shop);
    // Never there.
    symlink(home_folder.path(), site.join(".claude")).unwrap();
    let mut in_site = SignIns::of(&paths, Host::Claude, &site);
    in_site.keep(false);
    in_site.keep(true);
    // There, and then something else in its place.
    std::fs::remove_file(site.join(".claude")).unwrap();
    in_site.keep(false);
    std::fs::rename(site.join(".claude"), site.join("away")).unwrap();
    symlink(home_folder.path(), site.join(".claude")).unwrap();
    in_site.keep(false);
    in_site.keep(true);
    assert!(shop.join(SIGN_IN).exists());
}

#[test]
fn a_sign_in_behind_a_link_is_not_taken_and_nothing_outside_changes() {
    let (home_folder, paths) = world();
    let outside = home_folder.path().join("real-claude");
    put(&outside.join(".credentials.json"), "the person's own");
    let shop = home(&paths, Host::Claude, Path::new("/shop")).unwrap().home;
    symlink(&outside, shop.join(".claude")).unwrap();
    keep(&paths, &shop);
    assert!(!sign_ins(&paths, Host::Claude).join(SIGN_IN).exists());

    // Nor a sign-in that is itself a link.
    let site = home(&paths, Host::Claude, Path::new("/site")).unwrap().home;
    std::fs::create_dir_all(site.join(".claude")).unwrap();
    symlink(outside.join(".credentials.json"), site.join(SIGN_IN)).unwrap();
    keep(&paths, &site);
    assert!(!sign_ins(&paths, Host::Claude).join(SIGN_IN).exists());

    // With one shared, rv does not write it through the link.
    let blog = home(&paths, Host::Claude, Path::new("/blog")).unwrap().home;
    put(&blog.join(SIGN_IN), "the box's");
    keep(&paths, &blog);
    keep(&paths, &shop);
    assert_eq!(
        std::fs::read_to_string(outside.join(".credentials.json")).unwrap(),
        "the person's own"
    );
}

#[test]
fn opencode_shares_its_sign_ins_and_not_its_chats() {
    assert_eq!(sign_in_files(Host::Opencode), [OPENCODE_SIGN_INS, SIGN_IN]);
    assert_eq!(sign_in_files(Host::Codex), [".codex/auth.json"]);
}

#[test]
fn opencode_brings_its_sign_ins_from_before_until_a_box_shared_some() {
    let (_home, paths) = world();
    assert_eq!(opencode_aside(&paths), None);
    for chats in ["the first ones", "the last ones"] {
        put(&before(&paths, Host::Opencode).join(".local/share/opencode/opencode.db"), chats);
        home(&paths, Host::Opencode, Path::new("/shop")).unwrap();
    }
    let last = paths.boxes().join("home-before/opencode-2");
    // A start that failed did not use it up.
    assert_eq!(opencode_aside(&paths), Some(last.clone()));
    assert_eq!(opencode_aside(&paths), Some(last));
    let made = home(&paths, Host::Opencode, Path::new("/site")).unwrap();
    put(&made.home.join(OPENCODE_SIGN_INS), "what a box took out of it");
    share_sign_ins(&paths, Host::Opencode, &made.home).unwrap();
    assert_eq!(opencode_aside(&paths), None);
}

fn old_home(paths: &Paths) -> PathBuf {
    let old = before(paths, Host::Claude);
    put(&old.join(".local/bin/claude"), "the agent");
    put(&old.join(SIGN_IN), "signed in");
    put(&old.join(".claude/projects/-work/chat.jsonl"), "a chat of some project");
    old
}

#[test]
fn the_home_from_before_goes_aside_with_its_chats() {
    let (_home, paths) = world();
    let old = old_home(&paths);
    let made = home(&paths, Host::Claude, Path::new("/shop")).unwrap();
    let aside = made.put_aside.unwrap();
    assert_eq!(aside, paths.boxes().join("home-before/claude"));
    assert!(!old.exists());
    assert!(aside.join(".claude/projects/-work/chat.jsonl").exists());
    assert!(!aside.join(SIGN_IN).exists());
    // No box sees its chats, but it has the programs and the sign-in.
    assert!(!made.fills_programs);
    assert!(made.home.join(".local/bin/claude").exists());
    assert!(!made.home.join(".claude/projects").exists());
    share_sign_ins(&paths, Host::Claude, &made.home).unwrap();
    assert_eq!(std::fs::read_to_string(made.home.join(SIGN_IN)).unwrap(), "signed in");
    // Only once.
    let next = home(&paths, Host::Claude, Path::new("/site")).unwrap();
    assert!(next.put_aside.is_none());
}

#[test]
fn the_home_from_before_stays_while_an_earlier_box_uses_it() {
    let (home_folder, paths) = world();
    let old = old_home(&paths);
    let project = home_folder.path().join("shop");
    std::fs::create_dir(&project).unwrap();
    let run = Run::begin(&paths).unwrap();
    let copy = ProjectCopy::make(&project, run.folder()).unwrap().0;
    let record = Record {
        host: Host::Claude,
        started_at: Timestamp::now(),
        copy,
        keys: Vec::new(),
        seat: None,
        home: None,
    };
    run.write(&record).unwrap();
    assert_eq!(record.home(&paths), old);
    let made = home(&paths, Host::Claude, &project).unwrap();
    assert!(made.put_aside.is_none());
    assert!(old.join(".claude/projects/-work/chat.jsonl").exists());
    share_sign_ins(&paths, Host::Claude, &made.home).unwrap();
    assert_eq!(inode(&made.home.join(SIGN_IN)), inode(&old.join(SIGN_IN)));
    assert!(all(&paths, Host::Claude).contains(&old));
    drop(run);
    let later = home(&paths, Host::Claude, &project).unwrap();
    assert!(later.put_aside.is_some());
}
