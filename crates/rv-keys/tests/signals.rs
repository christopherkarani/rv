//! A signal sent to rv alone, as a process manager does it. In a file of its
//! own, because it reaches every run of this test's process.

#![allow(missing_docs, clippy::unwrap_used)]

use std::ffi::OsString;
use std::sync::Arc;

use rv_keys::Session;

#[test]
fn it_reaches_the_program() {
    let folder = tempfile::tempdir().unwrap();
    let done = folder.path().join("done");
    // A Mac does not tell rv whether hangups are ignored, so there rv leaves
    // them alone, and one would end this test.
    let linux = cfg!(target_os = "linux");
    let hang_up = if linux { "kill -HUP $PPID; sleep 0.3;" } else { "" };
    let script = format!(
        "trap 'echo got >> {done}' HUP USR1\ntrap 'echo end >> {done}; exit 9' TERM\n\
         {hang_up} kill -USR1 $PPID; sleep 0.3; kill -TERM $PPID\n\
         while :; do sleep 0.05; done",
        done = done.display()
    );
    let session = Session::start(Vec::new(), folder.path(), Arc::new(|_| {})).unwrap();
    let ended = session.run(&["sh", "-c", &script].map(OsString::from)).unwrap();
    assert_eq!(ended.code(), Some(9));
    let heard = std::fs::read_to_string(done).unwrap();
    assert_eq!(heard, if linux { "got\ngot\nend\n" } else { "got\nend\n" });
}
