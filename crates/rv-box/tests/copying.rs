//! What goes into a box, and what does not.

#![allow(
    missing_docs,
    unreachable_pub,
    clippy::unwrap_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod common;

use std::os::unix::fs::{PermissionsExt as _, symlink};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use rv_box::{Far, Progress, ProjectCopy};

use common::{World, files, git, names, put, read};

const STRIPE: &str = "sk_live_51H8abcdefGHIJKLmnop";

#[test]
fn both_copies_are_the_project_without_its_keys() {
    let world = World::new();
    put(&world.project, ".env", format!("STRIPE_SECRET_KEY={STRIPE}\nPORT=3000\n"));
    put(&world.project, "app/.env.local", format!("DB_PASSWORD=short\nSTRIPE_KEY={STRIPE}\n"));
    put(&world.project, "notes/calls.md", format!("curl -u {STRIPE}: https://x\n"));
    put(&world.project, "blob.bin", [&[0, 159, 146][..], STRIPE.as_bytes(), &[0, 255]].concat());
    let (copy, loans) = world.copy();
    for root in [&copy.before, &copy.work] {
        for (name, bytes) in files(root) {
            let text = String::from_utf8_lossy(&bytes);
            assert!(!text.contains(STRIPE) && !text.contains("=short"), "{name}: {text}");
        }
    }
    assert_eq!(files(&copy.before), files(&copy.work));
    assert_eq!(names(&copy.work), names(&world.project));
    // One value has one stand-in, so programs in the box agree on it.
    assert_eq!(loans.len(), 1);
    let env = read(&copy.work, ".env");
    assert!(env.contains(&loans[0].stand_in) && env.ends_with("PORT=3000\n"));
    assert!(read(&copy.work, "app/.env.local").contains(&loans[0].stand_in));
    assert!(read(&copy.work, "notes/calls.md").contains(&loans[0].stand_in));
    assert_eq!(read(&world.project, ".env"), format!("STRIPE_SECRET_KEY={STRIPE}\nPORT=3000\n"));
}

#[test]
fn who_waits_is_told_how_far_the_copy_is() {
    let world = World::without_git();
    for name in ["a.txt", "b/c.txt", "b/d.txt"] {
        put(&world.project, name, "x");
    }
    let progress = Progress::default();
    assert_eq!(progress.now(), Far::Found(0));
    let folder = tempfile::tempdir_in(&world.home).unwrap();
    ProjectCopy::make_watched(&world.project, folder.path(), &progress).unwrap();
    assert_eq!(progress.now(), Far::Copied(3, 3));
}

#[test]
fn a_file_with_keys_that_rv_cannot_read_stays_outside() {
    let world = World::new();
    put(&world.project, ".env", [b"A_KEY=".as_slice(), &[0, 0xfe], b"\n"].concat());
    // UTF-16, which rv reads and does not write.
    let windows = "\u{feff}password=river77lamp\n".encode_utf16().flat_map(u16::to_le_bytes);
    put(&world.project, "setup.ini", windows.collect::<Vec<_>>());
    put(&world.project, "big.env", "X_KEY=abc\n".repeat(200_000));
    put(&world.project, "deploy/id_ed25519", "-----BEGIN OPENSSH PRIVATE KEY-----\n");
    let (copy, _) = world.copy();
    let left_out = [".env", "big.env", "deploy/id_ed25519", "setup.ini"];
    assert_eq!(copy.left_out, left_out.map(Path::new));
    assert!(!names(&copy.work).iter().any(|name| copy.left_out.contains(&name.into())));
}

/// Whatever a file is called. One that Git tracks has its keys in the history
/// too, and a box has to be able to commit what it changes there.
#[test]
fn a_key_stays_outside_in_any_file_that_git_does_not_track() {
    let long = "a1B2c3D4e5F6g7H8i9J0k1L2";
    let pem = format!("-----BEGIN PRIVATE KEY-----\\n{long}{long}\\n-----END PRIVATE KEY-----\\n");
    let files = [
        ("config/database.yml", "production:\n  password: hunter2\n".to_owned(), "hunter2"),
        ("docker-compose.yml", "  POSTGRES_PASSWORD: hunter2\n".to_owned(), "hunter2"),
        ("src/client.ts", format!("const apiKey: string = \"{long}\";\n"), long),
        ("todo.md", format!("- the token is {long}\n- admin / MapleStone59#\n"), "MapleStone"),
        ("notes.txt", format!("xai-{long}\n"), long),
        ("local_settings.py", "DB_PASSWORD = 'river77lamp'\n".to_owned(), "river77lamp"),
        ("firebase.json", format!("{{\"private_key\": \"{pem}\"}}\n"), long),
    ];
    let world = World::new();
    put(&world.project, "src/words.ts", "export const labels = { password: 'Password' };\n");
    put(&world.project, "big.json", format!("{{\"token\": \"{long}\"}}\n").repeat(50_000));
    for (name, text, _) in &files {
        put(&world.project, name, text);
    }
    let (copy, _) = world.copy();
    for (name, _, key) in &files {
        for side in [&copy.before, &copy.work] {
            assert!(!read(side, name).contains(key), "{name}");
        }
    }
    assert_eq!(read(&copy.work, "src/words.ts"), read(&world.project, "src/words.ts"));
    // More than rv can put back.
    assert_eq!(copy.left_out, ["big.json"].map(Path::new));

    git(&world.project, &["add", "-A"]);
    git(&world.project, &["commit", "-qm", "all of it"]);
    let (copy, _) = world.copy();
    for (name, text, _) in &files {
        assert_eq!(&read(&copy.work, name), text);
    }
}

/// The data of a database in a container belongs to somebody else. The box
/// starts without it, and commits nothing about it.
#[test]
fn what_nobody_lets_rv_read_stays_outside() {
    if is_root() {
        // Root reads everything. A copy without a part of it is then the
        // same as one with keys in it that rv cannot take out.
        return a_file_with_keys_that_rv_cannot_read_stays_outside();
    }
    let world = World::new();
    for name in ["a.txt", "data/db/one", "data/db/deep/two", "names/three", "four"] {
        put(&world.project, name, "text\n");
    }
    git(&world.project, &["add", "-A"]);
    git(&world.project, &["commit", "-qm", "all of it"]);
    let shut = [("data/db", 0o000), ("names", 0o444), ("four", 0o000)];
    let shut = Shut::these(&world.project, &shut);
    let (copy, _) = world.copy();
    assert_eq!(copy.unread, ["data/db", "four", "names"].map(Path::new));
    assert_eq!((copy.left_out.len(), copy.files), (0, 2));
    assert!(["data/db", "names", "four"].iter().all(|name| !copy.work.join(name).exists()));
    assert_eq!(git(&copy.work, &["status", "--porcelain"]), "");

    // What the box puts there waits beside the project.
    put(&copy.work, "a.txt", "from the box\n");
    put(&copy.work, "data/db/one", "from the box\n");
    put(&copy.work, "data/new", "from the box\n");
    git(&copy.work, &["commit", "-qam", "from the box"]);
    assert_eq!(git(&copy.work, &["show", "--name-only", "--format="]), "a.txt\n");
    git(&copy.work, &["init", "-q", "names/other"]);
    let landed = world.land(&copy, &[]);
    let held: Vec<_> = landed.held.iter().map(|one| (one.path.as_path(), &*one.why)).collect();
    let why = "rv can't open the folder it belongs in";
    assert_eq!(held, [(Path::new("data/db/one"), why), (Path::new("names/other/.git"), why)]);
    drop(shut);
    assert_eq!(read(&world.project, "a.txt"), "from the box\n");
    assert_eq!(read(&world.project, "data/new"), "from the box\n");
    for name in ["data/db/one", "data/db/deep/two", "names/three", "four"] {
        assert_eq!(read(&world.project, name), "text\n");
    }
    assert!(!world.project.join("names/other").exists());
}

/// While the box ran, a program outside made a folder that is not for rv.
#[test]
fn a_new_folder_that_is_shut_stops_no_landing() {
    if is_root() {
        return a_file_with_keys_that_rv_cannot_read_stays_outside();
    }
    let world = World::new();
    put(&world.project, "a.txt", "text\n");
    let (copy, _) = world.copy();
    put(&copy.work, "a.txt", "from the box\n");
    put(&copy.work, "db/one", "from the box\n");
    put(&world.project, "db/one", "text\n");
    let shut = Shut::these(&world.project, &[("db", 0o000)]);
    let landed = world.land(&copy, &[]);
    drop(shut);
    assert_eq!((landed.files, landed.held.len()), (1, 1));
    assert_eq!(read(&world.project, "a.txt"), "from the box\n");
    assert_eq!(read(&world.project, "db/one"), "text\n");
}

/// Half a repository would be a broken one.
#[test]
fn a_repository_that_rv_cannot_read_is_an_error() {
    if is_root() {
        return a_file_with_keys_that_rv_cannot_read_stays_outside();
    }
    let world = World::new();
    put(&world.project, "a.txt", "text\n");
    git(&world.project, &["add", "-A"]);
    git(&world.project, &["commit", "-qm", "all of it"]);
    let _shut = Shut::these(&world.project, &[(".git/refs", 0o000)]);
    let why = world.try_copy_of(&world.project).unwrap_err().to_string();
    assert!(why.contains(".git/refs"), "{why}");
}

fn is_root() -> bool {
    rustix::process::geteuid().is_root()
}

/// Opens them again at the end: nobody could delete the folder of the test.
struct Shut(Vec<std::path::PathBuf>);

impl Shut {
    fn these(project: &Path, all: &[(&str, u32)]) -> Self {
        let shut = |(name, mode): &(&str, u32)| {
            let path = project.join(name);
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(*mode)).unwrap();
            path
        };
        Self(all.iter().map(shut).collect())
    }
}

impl Drop for Shut {
    fn drop(&mut self) {
        for path in &self.0 {
            let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755));
        }
    }
}

/// An old program writes one byte for each letter, and gets the same back.
#[test]
fn a_key_is_taken_out_of_a_file_that_is_no_utf8() {
    let world = World::new();
    let own = b"; gr\xfc\xdfe\ndb.password=gr\xfcn77lamp\nport=1\n";
    put(&world.project, "old.properties", own);
    let (copy, _) = world.copy();
    let shown = std::fs::read(copy.work.join("old.properties")).unwrap();
    assert!(shown.starts_with(b"; gr\xfc\xdfe\ndb.password=") && shown.ends_with(b"\nport=1\n"));
    assert!(!String::from_utf8_lossy(&shown).contains("77lamp"));
}

/// The history has them, and a box without them could only commit that they
/// are gone.
#[test]
fn a_private_key_that_git_tracks_goes_along_and_another_stays_outside() {
    let world = World::new();
    let pem = "-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----\n";
    put(&world.project, "tests/server.pem", pem);
    git(&world.project, &["add", "-A"]);
    git(&world.project, &["commit", "-qm", "a key for the tests"]);
    put(&world.project, "deploy.pem", pem);
    put(&world.project, "gcp-service-account.json", "{\"private_key\": \"-----BEGIN x\\n\"}\n");
    put(&world.project, "secrets.yml", format!("odd: |\n  {}", pem.replace('\n', "\n  ")));
    put(&world.project, ".git/refs/heads/id_rsa", read(&world.project, ".git/refs/heads/main"));
    let (copy, _) = world.copy();
    assert_eq!(copy.left_out, ["deploy.pem", "secrets.yml"].map(Path::new));
    assert_eq!(read(&copy.work, "tests/server.pem"), pem);
    assert!(
        read(&copy.work, "gcp-service-account.json").starts_with("{\"private_key\": \"hidden-")
    );
    assert_eq!(
        git(&copy.work, &["rev-parse", "id_rsa"]),
        git(&world.project, &["rev-parse", "main"])
    );
}

/// Files with keys that somebody committed long ago.
#[test]
fn a_box_that_commits_everything_commits_no_stand_in() {
    let world = World::new();
    let config = format!("live: {STRIPE}\nword: change-me-please\n");
    put(&world.project, ".env", format!("STRIPE_KEY={STRIPE}\nAPP_SECRET=change-me-please\n"));
    put(&world.project, "config.yml", &config);
    put(&world.project, "src/default.js", "secret || 'change-me-please'\n");
    put(&world.project, "big.env", "X_KEY=abc\n".repeat(200_000));
    git(&world.project, &["add", "-A"]);
    git(&world.project, &["commit", "-qm", "all of it"]);
    let (copy, _) = world.copy();
    assert!(!read(&copy.work, ".env").contains("change-me-please"));
    assert!(!read(&copy.work, "config.yml").contains(STRIPE));
    assert!(read(&copy.work, "config.yml").ends_with("word: change-me-please\n"));
    assert_eq!(read(&copy.work, "src/default.js"), "secret || 'change-me-please'\n");
    assert_eq!(copy.left_out, [Path::new("big.env")]);
    assert_eq!(git(&copy.work, &["status", "--porcelain"]), "");
    put(&copy.work, "src/default.js", "secret\n");
    git(&copy.work, &["add", "-A"]);
    git(&copy.work, &["commit", "-qam", "from the box"]);
    assert_eq!(git(&copy.work, &["show", "--name-only", "--format="]), "src/default.js\n");
    let landed = world.land(&copy, &[]);
    assert_eq!((landed.files, landed.commits), (1, 1));
    assert_eq!(git(&world.project, &["status", "--porcelain"]), "");
}

#[test]
fn links_are_copied_and_never_followed() {
    let world = World::new();
    put(&world.home, "secret.txt", "outside\n");
    symlink(world.home.join("secret.txt"), world.project.join("out")).unwrap();
    symlink(&world.home, world.project.join("home")).unwrap();
    symlink("README.md", world.project.join("in")).unwrap();
    let (copy, _) = world.copy();
    assert_eq!(copy.work.join("out").read_link().unwrap(), world.home.join("secret.txt"));
    assert!(copy.work.join("home").symlink_metadata().unwrap().is_symlink());
    assert!(!names(&copy.work).iter().any(|name| name.starts_with("home/")));
}

#[test]
fn what_is_no_file_or_is_made_again_stays_outside() {
    let world = World::new();
    let _socket = std::os::unix::net::UnixListener::bind(world.project.join("a.sock")).unwrap();
    let pipe = std::process::Command::new("mkfifo").arg(world.project.join("pipe")).status();
    assert!(pipe.unwrap().success());
    for made in ["node_modules/x/index.js", "crate/target/debug/app", "web/.next/cache"] {
        put(&world.project, made, "x");
    }
    put(&world.project, "crate/Cargo.toml", "[package]\n");
    put(&world.project, "maps/target/source.txt", "mine\n");
    let (copy, _) = world.copy();
    let names = names(&copy.work);
    for name in ["a.sock", "pipe", "node_modules", "crate/target", "web/.next"] {
        assert!(!names.contains(&name.to_owned()), "{name}");
    }
    assert!(names.contains(&"maps/target/source.txt".to_owned()));
}

#[test]
fn another_checkout_inside_is_an_empty_folder() {
    let world = World::new();
    git(&world.project, &["worktree", "add", "-q", ".worktrees/fix"]);
    put(&world.project, ".worktrees/fix/big.bin", "x".repeat(1000));
    let (copy, _) = world.copy();
    let names = names(&copy.work);
    assert!(names.contains(&".worktrees/fix".to_owned()));
    assert!(!names.iter().any(|name| name.starts_with(".worktrees/fix/")), "{names:?}");
    assert_eq!(git(&copy.work, &["status", "--porcelain"]), "");
}

/// Agents and people work in second checkouts, whose `.git` is a file that
/// names a folder the box does not have.
#[test]
fn a_project_that_is_a_second_checkout_gets_its_own_git() {
    let world = World::new();
    let second = world.home.join("second");
    git(&world.project, &["worktree", "add", "-q", "-b", "fix", second.to_str().unwrap()]);
    git(
        &world.project,
        &["remote", "add", "origin", "https://ann:hunter2hunter2@github.com/a/b.git"],
    );
    put(&second, "README.md", "changed\n");
    let (copy, loans) = world.copy_of(&second);
    assert_eq!(git(&copy.work, &["branch", "--show-current"]), "fix\n");
    assert_eq!(git(&copy.work, &["status", "--porcelain"]), " M README.md\n");
    assert_eq!(git(&copy.work, &["log", "--format=%s"]), "first\n");
    git(&copy.work, &["fsck", "--strict"]);
    let config = read(&copy.work, ".git/config");
    assert!(!config.contains("hunter2"), "{config}");
    assert_eq!(loans[0].key.sites[0].to_string(), "github.com");
}

/// A submodule's settings name its folder from inside the outer project.
#[test]
fn a_project_that_is_a_submodule_works_in_a_box() {
    let world = World::new();
    let outer = world.home.join("outer");
    std::fs::create_dir(&outer).unwrap();
    git(&outer, &["init", "-q"]);
    let from = world.project.to_str().unwrap();
    git(&outer, &["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", from, "lib"]);
    let (copy, _) = world.copy_of(&outer.join("lib"));
    assert_eq!(git(&copy.work, &["status", "--porcelain", "--branch"]), "## main...origin/main\n");
}

#[test]
fn borrowed_objects_come_along() {
    let world = World::new();
    let clone = world.home.join("clone");
    git(&world.home, &["clone", "-q", "--shared", "project", clone.to_str().unwrap()]);
    let (copy, _) = world.copy_of(&clone);
    git(&copy.work, &["fsck", "--strict"]);
    assert!(!copy.work.join(".git/objects/info/alternates").exists());
}

/// Git packs by itself after a commit, and other agents commit meanwhile.
#[test]
fn a_history_that_git_tidies_up_meanwhile_comes_whole() {
    let world = World::new();
    for number in 0..40 {
        put(&world.project, &format!("src/{number}.txt"), format!("{number}\n"));
        git(&world.project, &["add", "-A"]);
        git(&world.project, &["commit", "-qm", "more"]);
    }
    let is_over = AtomicBool::new(false);
    std::thread::scope(|scope| {
        scope.spawn(|| {
            let mut round = 0;
            while !is_over.load(Ordering::Relaxed) {
                for number in 0..5 {
                    put(&world.project, &format!("new/{number}.txt"), format!("{round}\n"));
                    git(&world.project, &["add", "-A"]);
                    git(&world.project, &["commit", "-qm", "again"]);
                    git(&world.project, &["branch", &format!("b{round}-{number}")]);
                }
                let tidy: &[&str] =
                    if round % 2 == 0 { &["gc", "-q", "--prune=now"] } else { &["repack", "-adq"] };
                git(&world.project, tidy);
                round += 1;
            }
        });
        let copies: Vec<_> = (0..25).map(|_| world.try_copy_of(&world.project)).collect();
        is_over.store(true, Ordering::Relaxed);
        for copy in copies {
            let (copy, _) = copy.unwrap();
            assert_eq!(copy.left_out, Vec::<std::path::PathBuf>::new());
            for side in [&copy.before, &copy.work] {
                git(side, &["fsck", "--strict", "--no-dangling"]);
                assert!(!git(side, &["log", "--oneline", "--all"]).is_empty());
            }
        }
    });
}

#[test]
fn modes_and_times_stay() {
    let world = World::new();
    put(&world.project, "run.sh", "#!/bin/sh\n");
    put(&world.project, "shut/in.txt", "x\n");
    let set = |name: &str, mode| {
        let path = world.project.join(name);
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).unwrap();
    };
    set("run.sh", 0o4755);
    set("shut", 0o555);
    let old = std::time::UNIX_EPOCH + std::time::Duration::from_secs(1_000_000_000);
    std::fs::File::open(world.project.join("run.sh")).unwrap().set_modified(old).unwrap();
    let (copy, _) = world.copy();
    let meta = copy.work.join("run.sh").metadata().unwrap();
    assert_eq!((meta.permissions().mode() & 0o7777, meta.modified().unwrap()), (0o755, old));
    assert_eq!(read(&copy.work, "shut/in.txt"), "x\n");
    set("shut", 0o755);
}

/// `cargo test --release -p rv-box -- --ignored --nocapture four_thousand`
#[test]
#[ignore = "measures how long a copy takes"]
fn four_thousand_files() {
    let world = World::new();
    put(&world.project, ".env", format!("STRIPE_SECRET_KEY={STRIPE}\n"));
    for number in 0..4000 {
        let name = format!("src/{}/{number}.rs", number % 100);
        put(&world.project, &name, format!("fn f{number}() {{}}\n").repeat(200));
    }
    let start = Instant::now();
    let (copy, _) = world.copy();
    let copied = start.elapsed();
    put(&copy.work, "src/1/1.rs", "changed\n");
    let start = Instant::now();
    let home = rv_box::home::Homecoming::look(&copy).unwrap();
    println!("copied in {copied:?}, compared in {:?}", start.elapsed());
    assert_eq!(home.changes.len(), 1);
}
