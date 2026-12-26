//! `rv run` below the screen: a real program with stand-ins, and what is left
//! when it has ended.

#![allow(
    missing_docs,
    unreachable_pub,
    clippy::unwrap_used,
    clippy::panic,
    clippy::indexing_slicing
)]

mod support;

use std::collections::HashMap;
use std::ffi::OsString;
use std::net::TcpStream;
use std::os::unix::fs::PermissionsExt as _;
use std::os::unix::process::ExitStatusExt as _;
use std::process::ExitStatus;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use rv_keys::proxy::{Outside, Use};
use rv_keys::{Key, KeyKind, Loan, Session, Site, Value};
use support::setup::REAL;
use support::{Api, HOST, api};

struct Run {
    api: Api,
    session: Session,
    loan: Loan,
    uses: Arc<Mutex<Vec<Use>>>,
    /// Where the program works, and where its certificates file is.
    folder: tempfile::TempDir,
}

fn start(name: &str) -> Run {
    let api = api();
    let key =
        Key { name: name.into(), sites: vec![Site::new(HOST)], kind: KeyKind::Sent, which: None };
    let loan = Loan::new(key, Value::new(REAL.into())).unwrap();
    let uses = Arc::new(Mutex::new(Vec::new()));
    let sink = Arc::clone(&uses);
    let world = Outside {
        more_roots: vec![api.root.clone()],
        addresses: HashMap::from([(format!("{HOST}:443"), api.address)]),
    };
    let folder = tempfile::tempdir().unwrap();
    let on_use = Arc::new(move |one| sink.lock().unwrap().push(one));
    let session = Session::start_in(vec![loan.clone()], folder.path(), on_use, world).unwrap();
    Run { api, session, loan, uses, folder }
}

fn shell(session: Session, script: &str) -> ExitStatus {
    let words = ["sh", "-c", script].map(OsString::from);
    session.run(&words).unwrap()
}

#[test]
fn a_program_uses_a_key_it_never_sees_and_nothing_is_left() {
    let run = start("EXAMPLE_KEY");
    let (address, trusted) = (run.session.proxy.address(), run.session.trusted_file.clone());
    let url = run.session.proxy.url();
    assert_eq!(std::fs::metadata(&trusted).unwrap().permissions().mode() & 0o777, 0o600);
    let out = run.folder.path().join("out");
    let script = format!(
        "exec > {out} 2>&1\n\
         curl -sS --max-time 20 -H \"Authorization: Bearer $EXAMPLE_KEY\" https://{HOST}/v1/charges\n\
         env > {out}.env; ps -o args= -p $$,$PPID; cat {trusted}",
        out = out.display(),
        trusted = trusted.display(),
    );
    let ended = shell(run.session, &script);
    let shown = std::fs::read_to_string(&out).unwrap();
    // Not shown when this fails: it is also the environment of this test.
    let inside = std::fs::read_to_string(out.with_extension("env")).unwrap();
    assert!(inside.contains(&run.loan.stand_in) && !inside.contains(REAL));
    assert!(ended.success(), "{shown}");
    assert!(shown.contains("GET /v1/charges Bearer sk_live_"), "{shown}");
    assert!(shown.contains(&run.loan.stand_in) && !shown.contains(REAL), "{shown}");
    assert!(run.api.heard.lock().unwrap()[0].contains(REAL));
    assert_eq!(run.uses.lock().unwrap()[0].keys, ["EXAMPLE_KEY"]);

    // It has ended: no port, no file, and a stand-in that opens nothing.
    assert!(TcpStream::connect(address).is_err());
    assert!(!trusted.exists());
    let late = support::setup::bare("curl")
        .args(["-sS", "--max-time", "5", "-x", &url, "-H"])
        .arg(format!("Authorization: Bearer {}", run.loan.stand_in))
        .arg(format!("https://{HOST}/late"))
        .output()
        .unwrap();
    assert!(!late.status.success());
    let straight = support::setup::bare("curl")
        .args(["-sSk", "--connect-to", &format!("{HOST}:443:{}", run.api.address), "-H"])
        .arg(format!("Authorization: Bearer {}", run.loan.stand_in))
        .arg(format!("https://{HOST}/straight"))
        .output()
        .unwrap();
    assert!(straight.status.success());
    let heard = run.api.heard.lock().unwrap().join("\n");
    assert!(heard.contains("/straight") && !heard.contains("/late"), "{heard}");
    assert_eq!(heard.matches(REAL).count(), 1, "{heard}");
}

#[test]
fn the_end_of_a_program_is_its_own() {
    assert_eq!(shell(start("K").session, "exit 7").code(), Some(7));
    assert_eq!(shell(start("K").session, "kill -9 $$").signal(), Some(9));
    let missing = start("K").session.run(&["no-such-program-here".into()]).unwrap_err();
    let rv_core::Error::File { source, .. } = missing else { panic!("{missing}") };
    assert_eq!(source.kind(), std::io::ErrorKind::NotFound);
}

/// A server that a program leaves behind keeps running, and holds nothing.
#[test]
fn a_program_left_behind_does_not_hold_rv_up() {
    let run = start("K");
    let address = run.session.proxy.address();
    let start = Instant::now();
    assert!(shell(run.session, "sleep 20 > /dev/null 2>&1 &").success());
    assert!(start.elapsed() < Duration::from_secs(10));
    // A program that another test starts at this moment has it until it begins.
    while TcpStream::connect(address).is_ok() {
        assert!(start.elapsed() < Duration::from_secs(10));
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// Programs that take an address from a variable get the second door.
#[test]
fn a_known_service_gets_its_address_variable() {
    let key = Key {
        name: "OPENAI_API_KEY".into(),
        sites: vec![Site::new("api.openai.com")],
        kind: KeyKind::Sent,
        which: None,
    };
    let loan = Loan::new(key, Value::new("sk-proj-0123456789abcdefghij".into())).unwrap();
    let folder = tempfile::tempdir().unwrap();
    let session = Session::start(vec![loan], folder.path(), Arc::new(|_| {})).unwrap();
    let door = session.proxy.door(&Site::new("api.openai.com"));
    let out = folder.path().join("out");
    shell(session, &format!("printf %s \"$OPENAI_BASE_URL\" > {}", out.display()));
    assert_eq!(std::fs::read_to_string(out).unwrap(), format!("{door}/v1"));
}
