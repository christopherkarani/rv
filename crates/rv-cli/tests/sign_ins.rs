//! OpenCode's own sign-ins reach every project's box, and its chats do not.
//! The program that moves them runs here as it does in a box.

#![allow(missing_docs, clippy::unwrap_used)]

use std::path::{Path, PathBuf};
use std::process::Command;

const SCRIPT: &str = include_str!("../src/screens/boxed/sign_ins.py");
const SCHEMA: &str = include_str!("common/opencode-2.6.7.sql");
/// Made of parts, so that no scanner takes it for a real key.
fn key(name: &str) -> String {
    ["sk", "made", "up", name].join("-")
}

/// One project's home, as the box sees it.
struct Home(PathBuf);

impl Home {
    fn new(at: &Path) -> Self {
        let home = Self(at.to_owned());
        std::fs::create_dir_all(at.join(".local/share/opencode")).unwrap();
        home.sql(SCHEMA);
        home
    }

    fn db(&self) -> PathBuf {
        self.0.join(".local/share/opencode/opencode.db")
    }

    fn sql(&self, sql: &str) {
        run_sql(&self.db(), sql);
    }

    fn rows(&self, query: &str) -> String {
        python(
            &format!(
                "import sqlite3,sys;b=sqlite3.connect(sys.argv[1]);print(b.execute({query:?}).fetchall())"
            ),
            &[self.db().as_os_str()],
        )
    }

    fn sign_in(&self, id: &str, value: &str, time: u64) {
        self.sql(&format!(
            "INSERT OR REPLACE INTO credential (id, integration_id, label, value, active, time_created, \
             time_updated) VALUES ('{id}', 'anthropic', 'key', '{value}', 1, 1, {time})"
        ));
    }

    fn chat(&self, words: &str) {
        self.sql(&format!(
            "INSERT INTO session_message (id, session_id, type, seq, time_created, time_updated, data) \
             VALUES ('m{}', 's', 'text', 1, 1, 1, '{words}')",
            words.len()
        ));
    }

    fn values(&self) -> String {
        self.rows("SELECT id, value FROM credential ORDER BY id")
    }
}

fn run_sql(db: &Path, sql: &str) {
    python(
        "import sqlite3,sys;b=sqlite3.connect(sys.argv[1]);b.executescript(sys.argv[2]);b.commit()",
        &[db.as_os_str(), sql.as_ref()],
    );
}

fn python(code: &str, words: &[&std::ffi::OsStr]) -> String {
    let output = Command::new("python3").args(["-I", "-c", code]).args(words).output().unwrap();
    assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
    String::from_utf8(output.stdout).unwrap().trim().to_owned()
}

fn moves(way: &str, home: &Home, shared: &Path, before: Option<&Path>) {
    let mut words = vec![way.into(), home.db().into_os_string(), shared.as_os_str().to_owned()];
    words.extend(before.map(|before| before.as_os_str().to_owned()));
    let words: Vec<&std::ffi::OsStr> = words.iter().map(std::ffi::OsString::as_os_str).collect();
    python(SCRIPT, &words);
}

#[test]
fn a_sign_in_reaches_every_project_and_a_chat_none() {
    let folder = tempfile::tempdir().unwrap();
    let shared = folder.path().join("shared/sign-ins.db");
    let shop = Home::new(&folder.path().join("shop"));
    let site = Home::new(&folder.path().join("site"));
    shop.chat("the plans of the shop");
    moves("in", &shop, &shared, None);
    shop.sign_in("c1", &key("first"), 10);
    moves("out", &shop, &shared, None);

    let bytes = std::fs::read(&shared).unwrap();
    assert!(!bytes.windows(9).any(|part| part == b"the plans"));
    let tables = python(
        "import sqlite3,sys;b=sqlite3.connect(sys.argv[1]);\
         print(sorted(n for (n,) in b.execute(\"SELECT name FROM sqlite_master WHERE type='table'\")))",
        &[shared.as_os_str()],
    );
    assert_eq!(tables, "['account', 'account_state', 'control_account', 'credential']");
    assert!(!folder.path().join("shared/sign-ins.db-wal").exists());

    moves("in", &site, &shared, None);
    assert_eq!(site.values(), format!("[('c1', '{}')]", key("first")));
    assert_eq!(site.rows("SELECT count(*) FROM session_message"), "[(0,)]");

    // Renewed in one project, it is the new one in the other.
    site.sign_in("c1", &key("renewed"), 20);
    moves("out", &site, &shared, None);
    moves("in", &shop, &shared, None);
    assert_eq!(shop.values(), format!("[('c1', '{}')]", key("renewed")));

    // An older one does not win.
    shop.sign_in("c1", &key("older"), 5);
    moves("out", &shop, &shared, None);
    moves("in", &site, &shared, None);
    assert_eq!(site.values(), format!("[('c1', '{}')]", key("renewed")));
}

#[test]
fn a_sign_out_reaches_every_project_and_does_not_come_back() {
    let folder = tempfile::tempdir().unwrap();
    let shared = folder.path().join("sign-ins.db");
    let shop = Home::new(&folder.path().join("shop"));
    let site = Home::new(&folder.path().join("site"));
    moves("in", &shop, &shared, None);
    shop.sign_in("c1", &key("one"), 10);
    shop.sign_in("c2", &key("two"), 10);
    moves("out", &shop, &shared, None);
    moves("in", &site, &shared, None);

    // Signed out of one in the shop's box.
    shop.sql("DELETE FROM credential WHERE id = 'c1'");
    moves("out", &shop, &shared, None);
    // The site's box had it all along, and does not give it back.
    moves("out", &site, &shared, None);
    moves("in", &site, &shared, None);
    assert_eq!(site.values(), format!("[('c2', '{}')]", key("two")));
    moves("in", &shop, &shared, None);
    assert_eq!(shop.values(), format!("[('c2', '{}')]", key("two")));
    // A new one in a project that had none before is new to all.
    let blog = Home::new(&folder.path().join("blog"));
    blog.sign_in("c3", &key("three"), 30);
    moves("in", &blog, &shared, None);
    moves("out", &blog, &shared, None);
    moves("in", &shop, &shared, None);
    assert!(shop.values().contains("c3"), "{}", shop.values());
}

#[test]
fn the_home_from_before_gives_its_sign_ins_once_and_no_chat() {
    let folder = tempfile::tempdir().unwrap();
    let shared = folder.path().join("sign-ins.db");
    let before = Home::new(&folder.path().join("before"));
    before.sign_in("old", &key("old"), 7);
    before.chat("a chat from before");
    let shop = Home::new(&folder.path().join("shop"));
    moves("in", &shop, &shared, Some(&before.db()));
    assert_eq!(shop.values(), format!("[('old', '{}')]", key("old")));
    assert_eq!(shop.rows("SELECT count(*) FROM session_message"), "[(0,)]");
    // Shared at once, without waiting for the box to end.
    let site = Home::new(&folder.path().join("site"));
    moves("in", &site, &shared, None);
    assert_eq!(site.values(), format!("[('old', '{}')]", key("old")));
    let bytes = std::fs::read(&shared).unwrap();
    assert!(!bytes.windows(6).any(|part| part == b"a chat"));
}

#[test]
fn it_asks_for_no_value() {
    // Every statement names columns, and only counts and names come back.
    for line in SCRIPT.lines().filter(|line| line.contains("fetch")) {
        assert!(
            line.contains("changes()") || line.contains("SCHEMA") || line.contains("name"),
            "{line}"
        );
    }
}
