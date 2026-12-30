//! OpenCode's seat, from inside its box: see [`rv_box::seat`].

use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::SystemTime;

use rv_box::homes::OPENCODE_SIGN_INS;
use rv_core::Paths;

use super::inside::{TO_GET, is_done};

/// Which models the person used last. OpenCode keeps it beside the address of
/// its program, and it is the same for all boxes.
const MODELS: &str = "opencode/model.json";

/// This box's database.
fn own(paths: &Paths) -> PathBuf {
    std::env::var_os("OPENCODE_DB")
        .map_or_else(|| paths.home().join(".local/share/opencode/opencode.db"), PathBuf::from)
}

/// Without it OpenCode starts too: with a new database, or with a chat that
/// goes on by itself.
pub(super) fn settle(paths: &Paths) {
    let mut python = Command::new("/usr/bin/python3");
    let _ = is_done(python.args(["-I", "-c", include_str!("seat.py")]).arg(own(paths)), TO_GET);
}

/// Before OpenCode starts: the sign-ins of every project come into its
/// database, and those of the home from before too, when the box has it.
/// Without them OpenCode starts, and asks.
pub(super) fn bring_sign_ins(paths: &Paths, opencode: &Path, before: &Path) {
    let before = Some(before).filter(|before| before.exists());
    let has_any = before.is_some() || paths.home().join(OPENCODE_SIGN_INS).exists();
    if has_any && !own(paths).exists() {
        // In a new project OpenCode makes its database first. Alone, this
        // leaves no program of it in the background.
        let mut makes = Command::new(opencode);
        let _ = is_done(makes.args(["auth", "list", "--standalone"]), TO_GET);
    }
    sign_ins(paths, "in", before);
}

/// Once OpenCode ended: what changed in its sign-ins goes to every project.
pub(super) fn give_sign_ins(paths: &Paths) {
    sign_ins(paths, "out", None);
}

fn sign_ins(paths: &Paths, way: &str, before: Option<&Path>) {
    let mut python = Command::new("/usr/bin/python3");
    python.args(["-I", "-c", include_str!("sign_ins.py"), way]).arg(own(paths));
    python.arg(paths.home().join(OPENCODE_SIGN_INS)).args(before);
    let _ = is_done(&mut python, TO_GET);
}

/// Brings the models chosen last, in whichever box, to where rv looks.
pub(super) fn gather_models(paths: &Paths) {
    let state = paths.home().join(".local/state");
    let shared = state.join(MODELS);
    let seats = state.read_dir().into_iter().flatten().flatten();
    let seats = seats.filter(|seat| seat.file_name().to_string_lossy().starts_with("opencode-"));
    let newest = seats.map(|seat| seat.path().join(MODELS)).max_by_key(|file| touched(file));
    if let Some(newest) = newest.filter(|file| touched(file) > touched(&shared)) {
        put(&newest, &shared);
    }
}

/// And from there to this box's own seat.
pub(super) fn hand_out_models(paths: &Paths) {
    if let Some(own) = std::env::var_os("XDG_STATE_HOME") {
        put(&paths.home().join(".local/state").join(MODELS), &PathBuf::from(own).join(MODELS));
    }
}

fn touched(file: &Path) -> Option<SystemTime> {
    file.metadata().and_then(|file| file.modified()).ok()
}

/// Another box may be reading it: it finds the old file or the new one.
fn put(from: &Path, to: &Path) {
    let half = to.with_extension(format!("half-{}", std::process::id()));
    let _ = to
        .parent()
        .map_or(Ok(()), std::fs::create_dir_all)
        .and_then(|()| std::fs::copy(from, &half))
        .and_then(|_| std::fs::rename(&half, to));
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::PermissionsExt as _;

    use super::*;

    const SCHEMA: &str = include_str!("../../../tests/common/opencode-2.6.7.sql");

    fn sql(database: &Path, sql: &str) -> String {
        let code = "import sqlite3,sys;b=sqlite3.connect(sys.argv[1]);b.executescript(sys.argv[2])\n\
                    print([one for (one,) in b.execute('SELECT id FROM credential')])";
        let mut python = Command::new("/usr/bin/python3");
        let said = python.args(["-I", "-c", code]).arg(database).arg(sql).output().unwrap();
        assert!(said.status.success(), "{}", String::from_utf8_lossy(&said.stderr));
        String::from_utf8(said.stdout).unwrap().trim().to_owned()
    }

    /// One that makes its database when it lists its sign-ins, as OpenCode
    /// does, and leaves nothing running only when it is asked to be alone.
    fn opencode(folder: &Path) -> PathBuf {
        let schema = folder.join("schema.sql");
        std::fs::write(&schema, SCHEMA).unwrap();
        let program = folder.join("opencode");
        let text = format!(
            "#!/bin/sh\n[ \"$*\" = 'auth list --standalone' ] || exit 1\n\
             exec /usr/bin/python3 -I -c 'import os,sqlite3,sys\n\
             b=sqlite3.connect(sys.argv[1]+\"/made.db\");b.executescript(open(sys.argv[2]).read());b.close()\n\
             os.rename(sys.argv[1]+\"/made.db\",sys.argv[1]+\"/opencode.db\")' \
             \"$(cat '{}')\" '{}'\n",
            folder.join("where").display(),
            schema.display()
        );
        std::fs::write(&program, text).unwrap();
        std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
        program
    }

    #[test]
    fn a_new_project_starts_with_the_sign_ins_of_the_others() {
        let folder = tempfile::tempdir().unwrap();
        let program = opencode(folder.path());
        let nothing = folder.path().join("no-database");
        let place = |name: &str| {
            let home = folder.path().join(name);
            let paths = Paths::at(home.join(".rv"), &home);
            let below = paths.home().join(".local/share/opencode");
            std::fs::create_dir_all(&below).unwrap();
            std::fs::write(folder.path().join("where"), below.to_str().unwrap()).unwrap();
            paths
        };
        let shop = place("shop");
        // With nothing to bring OpenCode is not started for it.
        bring_sign_ins(&shop, &program, &nothing);
        assert!(!own(&shop).exists());
        sql(&own(&shop), SCHEMA);
        sql(
            &own(&shop),
            "INSERT INTO credential (id, integration_id, label, value, active, time_created, \
             time_updated) VALUES ('c1', 'made-up', 'key', 'none', 1, 1, 1)",
        );
        give_sign_ins(&shop);

        let site = place("site");
        std::fs::copy(shop.home().join(OPENCODE_SIGN_INS), site.home().join(OPENCODE_SIGN_INS))
            .unwrap();
        bring_sign_ins(&site, &program, &nothing);
        assert_eq!(sql(&own(&site), ""), "['c1']");

        // And with those of the home from before, before any were shared.
        let blog = place("blog");
        bring_sign_ins(&blog, &program, &own(&shop));
        assert_eq!(sql(&own(&blog), ""), "['c1']");
        assert!(blog.home().join(OPENCODE_SIGN_INS).exists());
    }
}
