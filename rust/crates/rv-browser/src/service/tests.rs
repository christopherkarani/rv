//! The service as rv starts it. Most of this needs only Python; what needs a
//! real Chromium is run by hand:
//!
//! `RV_CHROMIUM=/path/to/chrome cargo test -p rv-browser -- --ignored`, as
//! `root`, because the service is `root` in a box.

use std::io::{BufRead as _, BufReader, Read as _};
use std::time::Instant;

use super::*;
use crate::logins::tests::{nowhere, two};

mod chromium;
mod world;

/// The service with another root folder than the box's.
fn command(root: &Path) -> Command {
    let [python, words @ ..] = program();
    let mut command = Command::new(python);
    command.args(words).env("RV_TEST_ROOT", root);
    command
}

/// An agent, or a person who watches.
struct End {
    to: UnixStream,
    from: BufReader<UnixStream>,
    asked: u64,
}

impl End {
    fn new(stream: UnixStream) -> Self {
        stream.set_read_timeout(Some(Duration::from_secs(30))).unwrap();
        Self { to: stream.try_clone().unwrap(), from: BufReader::new(stream), asked: 0 }
    }

    fn watch(socket: &Path) -> Self {
        Self::new(UnixStream::connect(socket).unwrap())
    }

    fn say(&mut self, value: &Value) {
        self.to.write_all(&lines::line(value)).unwrap();
    }

    fn hear(&mut self) -> Value {
        let line = lines::next(&mut self.from, LONGEST).expect("a line");
        serde_json::from_slice(&line).unwrap()
    }

    /// The next message of a kind. Pictures are seen on the way.
    fn wait(&mut self, kind: &str) -> Value {
        loop {
            let mut said = self.hear();
            if said.get("frame").is_some() {
                let seen = json!({"do": "seen", "n": said["n"]});
                self.say(&seen);
            }
            if let Some(value) = said.get_mut(kind) {
                return value.take();
            }
        }
    }

    fn ask(&mut self, method: &str, params: &Value) -> Value {
        self.asked += 1;
        self.say(&json!({"jsonrpc": "2.0", "id": self.asked, "method": method, "params": params}));
        let answer = self.hear();
        assert_eq!(answer["id"], self.asked);
        answer
    }

    fn call(&mut self, tool: &str, arguments: &Value) -> Value {
        self.ask("tools/call", &json!({"name": tool, "arguments": arguments}))["result"].take()
    }
}

#[test]
fn the_tools_are_whole() {
    let tools = tools();
    let names: Vec<&str> =
        tools.as_array().unwrap().iter().map(|tool| tool["name"].as_str().unwrap()).collect();
    assert_eq!(names.len(), 11);
    for name in names {
        // Each has its own piece of the service.
        assert!(PROGRAM.contains(&format!("    def do_{name}(self, seat")), "{name}");
    }
}

/// Without Chromium: everything but the pages.
#[test]
fn agents_and_people_each_hear_what_is_theirs() {
    let home = tempfile::tempdir().unwrap();
    let [logins, other] = two(home.path());
    let site = Site::parse("shop.com").unwrap();
    other.keep(&site, json!({"cookies": [], "storage": {}}), true).unwrap();
    let browser = Browser::new(logins).unwrap();
    assert_eq!(browser.sign_ins(), 1);
    let socket = home.path().join(SOCKET);
    // An agent may come before the service is there.
    let early = {
        let browser = browser.clone();
        thread::spawn(move || browser.connect("claude"))
    };
    let running = browser.start(command(home.path()), &[], &socket).unwrap();
    let mut claude = End::new(early.join().unwrap().unwrap());
    let mut codex = End::new(browser.connect("codex").unwrap());

    let hello = claude.ask("initialize", &json!({"protocolVersion": "2025-06-18"}));
    let about = hello["result"]["instructions"].as_str().unwrap();
    assert!(about.contains("signed it in to: shop.com"), "{about}");
    assert!(about.contains(rv_core::paths::COMMAND_NAME), "{about}");
    // What needs no answer gets none.
    claude.say(&json!({"jsonrpc": "2.0", "method": "notifications/initialized"}));
    claude.to.write_all(b"not a line of it\n").unwrap();
    assert_eq!(codex.ask("tools/list", &json!({}))["result"]["tools"], tools());
    for (tool, words, says) in [
        ("cookies", json!({}), "no tool called cookies"),
        ("open", json!({}), "open needs url"),
        ("open", json!({"url": 7}), "url must be words"),
        ("resize", json!({"width": true}), "width must be a whole number"),
        ("open", json!({"url": "localhost:3000"}), "could not do that"),
    ] {
        let answer = claude.call(tool, &words);
        assert_eq!(answer["isError"], true, "{answer}");
        assert!(answer["content"][0]["text"].as_str().unwrap().contains(says), "{answer}");
    }
    assert_eq!(codex.ask("ping", &json!({}))["result"], json!({}));

    let mut person = End::watch(&socket);
    assert_eq!(person.wait("state")["sites"], json!(["shop.com"]));
    // Nobody who watches may speak for an agent, or see what is kept.
    person.say(&json!({"do": "ask", "seat": 1, "say": {}}));
    person.say(&json!({"do": "share", "site": "localhost:3000"}));
    assert!(person.wait("error").as_str().unwrap().contains("rv2 browser"));
    person.say(&json!({"do": "forget", "site": "shop.com"}));
    assert_eq!(person.wait("forgot"), "shop.com");
    assert!(other.sites().is_empty());

    // An agent that leaves does not take the others with it.
    drop(codex);
    assert_eq!(claude.ask("ping", &json!({}))["result"], json!({}));

    drop(running);
    assert_eq!(claude.from.read_to_end(&mut Vec::new()).unwrap(), 0);
    let _ = person.from.read_until(0, &mut Vec::new());
    assert!(browser.connect("claude").is_err());
    let patience = Instant::now() + Duration::from_secs(5);
    while socket.exists() {
        assert!(Instant::now() < patience, "the socket stays");
        thread::sleep(Duration::from_millis(10));
    }
}

#[test]
fn a_box_whose_browser_does_not_come_up_says_so() {
    let home = tempfile::tempdir().unwrap();
    let browser = Browser::signed_out(nowhere(home.path()));
    let socket = home.path().join(SOCKET);
    assert!(browser.start(Command::new("/nowhere/msb"), &[], &socket).is_err());
    assert!(browser.connect("claude").is_err());

    // Or it starts, and is not the browser.
    let browser = Browser::signed_out(nowhere(home.path()));
    let socket = home.path().join("2.sock");
    let _running = browser.start(Command::new("false"), &[], &socket).unwrap();
    let asked = Instant::now();
    assert!(browser.connect("claude").is_err());
    assert!(asked.elapsed() < Duration::from_secs(10));
}
