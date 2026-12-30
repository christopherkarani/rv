//! OpenCode's seat, from inside its box: see [`rv_box::seat`].

use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::SystemTime;

use rv_core::Paths;

use super::inside::{TO_GET, is_done};

/// Which models the person used last. OpenCode keeps it beside the address of
/// its program, and it is the same for all boxes.
const MODELS: &str = "opencode/model.json";

/// OpenCode's own sign-ins, apart from its chats, in a file that every
/// project's home shares (`sign_ins.py`).
pub(crate) const SIGN_INS: &str = ".local/share/opencode/sign-ins.db";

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
pub(super) fn bring_sign_ins(paths: &Paths, before: &Path) {
    sign_ins(paths, "in", Some(before).filter(|before| before.exists()));
}

/// Once OpenCode ended: what changed in its sign-ins goes to every project.
pub(super) fn give_sign_ins(paths: &Paths) {
    sign_ins(paths, "out", None);
}

fn sign_ins(paths: &Paths, way: &str, before: Option<&Path>) {
    let mut python = Command::new("/usr/bin/python3");
    python.args(["-I", "-c", include_str!("sign_ins.py"), way]).arg(own(paths));
    python.arg(paths.home().join(SIGN_INS)).args(before);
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
