//! The anonymous counts, with a stand-in for PostHog on this computer.

#![allow(missing_docs, clippy::unwrap_used, clippy::indexing_slicing)]

mod common;

use std::io::{Read as _, Write as _};
use std::net::TcpListener;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::mpsc::{Receiver, channel};
use std::time::Duration;

use common::Installed;
use jiff::{SignedDuration, Timestamp};
use serde_json::{Value, json};

/// Takes what is posted to it, and says no when `is_down`.
struct PostHog {
    address: String,
    posts: Receiver<Value>,
}

impl PostHog {
    fn new() -> Self {
        let door = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = format!("http://{}", door.local_addr().unwrap());
        let (tell, posts) = channel();
        std::thread::spawn(move || {
            for stream in door.incoming() {
                let mut stream = stream.unwrap();
                let mut text = Vec::new();
                let mut chunk = [0; 4096];
                let body = loop {
                    let read = stream.read(&mut chunk).unwrap();
                    text.extend_from_slice(&chunk[..read]);
                    let said = String::from_utf8_lossy(&text).into_owned();
                    let Some((head, body)) = said.split_once("\r\n\r\n") else { continue };
                    assert!(head.starts_with("POST /batch/ "), "{head}");
                    let length = head.to_lowercase();
                    let length = length.split_once("content-length: ").unwrap().1;
                    if body.len() >= length.split("\r\n").next().unwrap().parse().unwrap() {
                        break body.to_owned();
                    }
                };
                stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}").unwrap();
                if tell.send(serde_json::from_str(&body).unwrap()).is_err() {
                    return;
                }
            }
        });
        Self { address, posts }
    }

    /// The events of the next post.
    fn hears(&self) -> Vec<Value> {
        let post = self.posts.recv_timeout(Duration::from_secs(20)).unwrap();
        assert_eq!(post["api_key"], "phc_test");
        post["batch"].as_array().unwrap().clone()
    }

    fn hears_nothing(&self) -> bool {
        self.posts.recv_timeout(Duration::from_millis(500)).is_err()
    }
}

struct Computer {
    rv: Installed,
    address: String,
    say_no: Option<(&'static str, &'static str)>,
}

impl Computer {
    fn new(posthog: &PostHog) -> Self {
        let rv = Installed::with_project();
        std::fs::create_dir(rv.home.path().join(".claude")).unwrap();
        Self { rv, address: posthog.address.clone(), say_no: None }
    }

    fn at(&self, file: &str) -> PathBuf {
        self.rv.home.path().join(".rv2").join(file)
    }

    fn rv(&self, args: &[&str], input: &str) -> String {
        let mut rv = Command::new(self.at("bin/rv"));
        rv.args(args)
            .current_dir(self.rv.project())
            .env("RV_POSTHOG_API_KEY", "phc_test")
            .env("RV_POSTHOG_HOST", &self.address)
            .env("NO_PROXY", "127.0.0.1")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        for name in ["DO_NOT_TRACK", "RV_ANALYTICS", "RV_ANALYTICS_ID", "CI", "CLAUDECODE"] {
            rv.env_remove(name);
        }
        for name in ["CLAUDE_CODE_ENTRYPOINT", "CODEX_CI", "OPENCODE", "CURSOR_AGENT"] {
            rv.env_remove(name);
        }
        rv.envs(self.say_no);
        let mut rv = rv.spawn().unwrap();
        rv.stdin.take().unwrap().write_all(input.as_bytes()).unwrap();
        let done = rv.wait_with_output().unwrap();
        String::from_utf8([done.stdout, done.stderr].concat()).unwrap()
    }

    fn agent_runs(&self, command: &str) {
        self.rv(&["hook", "claude"], &Installed::call(&self.rv.project(), command));
    }

    /// Two hours go by.
    fn later(&self) {
        let _ = std::fs::remove_file(self.at("analytics/.looked"));
        self.edit_state(|state| {
            let installed: Timestamp = state["installed"].as_str().unwrap().parse().unwrap();
            state["installed"] = json!(installed - SignedDuration::from_hours(2));
        });
    }

    fn edit_state(&self, edit: impl FnOnce(&mut Value)) {
        let file = self.at("analytics/state.json");
        let mut state = serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
        edit(&mut state);
        std::fs::write(file, state.to_string()).unwrap();
    }
}

const NOTICE: &str = "Anonymized analytics on · opt out: rv2 analytics off";

#[test]
fn what_is_sent_is_counts() {
    let posthog = PostHog::new();
    let computer = Computer::new(&posthog);
    // Nothing goes before the person has heard of it.
    computer.agent_runs("cargo test");
    computer.rv(&["log"], "");
    assert!(posthog.hears_nothing() && !computer.at("analytics").exists());

    let first = computer.rv(&["setup"], "");
    assert!(first.contains(NOTICE), "{first}");
    let events = posthog.hears();
    assert_eq!(events.len(), 1);
    let (install, about) = (&events[0], &events[0]["properties"]);
    assert_eq!(install["event"], "install");
    let id = about["distinct_id"].as_str().unwrap();
    assert_eq!((id.len(), id.as_bytes()[14]), (36, b'4'));
    let all: Vec<&str> = about.as_object().unwrap().keys().map(String::as_str).collect();
    let known = "distinct_id $process_person_profile $geoip_disable $ip product rv_version os arch \
                 macos_version macos_build";
    assert_eq!(all, known.split_whitespace().collect::<Vec<_>>());
    assert_eq!(
        (&about["product"], &about["$process_person_profile"]),
        (&"rv2".into(), &false.into())
    );
    assert!(!computer.rv(&["setup"], "").contains(NOTICE));

    computer.agent_runs("echo a-word-of-mine");
    computer.agent_runs("git reset --hard");
    computer.agent_runs("git reset --hard");
    computer.rv(&["frobnicate"], "");
    computer.rv(&["why"], "");
    assert!(posthog.hears_nothing(), "it looked less than an hour ago");
    computer.later();
    computer.agent_runs("ls");
    let events = posthog.hears();
    let names: Vec<&Value> = events.iter().map(|event| &event["event"]).collect();
    assert_eq!(names, ["first_stop", "daily_active"]);
    let stop = &events[0]["properties"];
    assert_eq!(
        (&stop["rule"], &stop["minutes_since_install"]),
        (&"git:discard-changes".into(), &120.into())
    );
    let day = &events[1]["properties"];
    let counts = ["allow_count", "deny_count", "indeterminate_count"].map(|name| day[name].clone());
    assert_eq!(counts, [json!(2), json!(2), json!(0)]);
    assert_eq!((&day["host_claude"], &day["host_codex"]), (&"wired".into(), &"skipped".into()));
    let typed = ["cmd_setup", "cmd_unknown_usage", "cmd_why"].map(|name| day[name].clone());
    assert_eq!(typed, [json!(2), json!(1), json!(1)]);
    assert_eq!(day["distinct_id"], id);
    let text = serde_json::to_string(&events).unwrap();
    for private in ["a-word-of-mine", "frobnicate", "reset", "shop", "tmp", "home"] {
        assert!(!text.contains(private), "{private}: {text}");
    }

    // Once a day, and the first stop once.
    computer.agent_runs("git reset --hard");
    computer.later();
    computer.agent_runs("ls");
    assert!(posthog.hears_nothing());

    // The next day. A box ended meanwhile, and wrote down what it stopped
    // before the last count.
    let folder = computer.at("log");
    let log = std::fs::read_dir(&folder).unwrap().next().unwrap().unwrap().path();
    let mut lines = std::fs::read_to_string(&log).unwrap();
    let is_stop = |line: &&str| line.contains(r#""stopped":true"#);
    let mut late: Value = serde_json::from_str(lines.lines().find(is_stop).unwrap()).unwrap();
    late["id"] = json!("fromabox");
    lines.push_str(&format!("{late}\n"));
    std::fs::write(&log, lines).unwrap();
    computer.edit_state(|state| state["day"] = json!("2026-01-01"));
    computer.later();
    computer.agent_runs("ls");
    let events = posthog.hears();
    let day = &events[0]["properties"];
    assert_eq!((events.len(), &events[0]["event"]), (1, &"daily_active".into()));
    assert_eq!((&day["allow_count"], &day["deny_count"]), (&json!(2), &json!(2)));
}

#[test]
fn what_cannot_be_sent_waits() {
    let posthog = PostHog::new();
    let mut computer = Computer::new(&posthog);
    // Nobody listens there.
    computer.address = "http://127.0.0.1:9".to_owned();
    computer.rv(&["setup"], "");
    let going = computer.at("analytics/going.jsonl");
    let is_kept = || std::fs::read_to_string(&going).is_ok_and(|text| text.contains("install"));
    for _ in 0..200 {
        if is_kept() && !computer.at("analytics/waiting.jsonl").exists() {
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    let kept: Value =
        serde_json::from_str(std::fs::read_to_string(&going).unwrap().lines().next().unwrap())
            .unwrap();
    computer.address.clone_from(&posthog.address);
    computer.later();
    // The one that failed may still hold the lock for a moment.
    std::thread::sleep(Duration::from_millis(300));
    computer.agent_runs("ls");
    let events = posthog.hears();
    assert_eq!(events[0]["uuid"], kept["uuid"]);
    assert!(events.iter().filter(|event| event["event"] == "install").count() == 1);
    computer.later();
    computer.agent_runs("ls");
    assert!(posthog.hears_nothing() && !going.exists());
}

#[test]
fn a_no_is_a_no() {
    let posthog = PostHog::new();
    let mut computer = Computer::new(&posthog);
    computer.rv(&["setup"], "");
    posthog.hears();
    let page = computer.rv(&["analytics"], "");
    assert!(
        page.contains("never commands, paths or keys") && page.contains("rv2 analytics off"),
        "{page}"
    );
    let off = computer.rv(&["analytics", "off"], "");
    assert!(off.contains("Analytics are off"), "{off}");
    assert!(!computer.at("analytics").exists());
    let config = std::fs::read_to_string(computer.at("config.json")).unwrap();
    assert_eq!(serde_json::from_str::<Value>(&config).unwrap()["analytics"]["enabled"], false);
    computer.agent_runs("git reset --hard");
    assert!(!computer.rv(&["setup"], "").contains(NOTICE));
    assert!(posthog.hears_nothing() && !computer.at("analytics").exists());
    // Only a person turns it on again.
    let on = computer.rv(&["analytics", "on"], "");
    assert!(on.contains("Only a person can turn analytics on"), "{on}");
    assert!(computer.rv(&["analytics"], "").contains("nothing is sent"));

    // The environment's no also reaches the hooks of apps that do not see it.
    std::fs::remove_file(computer.at("config.json")).unwrap();
    assert!(computer.rv(&["setup"], "").contains(NOTICE));
    posthog.hears();
    computer.say_no = Some(("DO_NOT_TRACK", "1"));
    let page = computer.rv(&["analytics"], "");
    assert!(page.contains("DO_NOT_TRACK is set"), "{page}");
    computer.say_no = None;
    computer.agent_runs("ls");
    assert!(posthog.hears_nothing() && !computer.at("analytics").exists());
}

#[test]
fn a_build_without_a_key_does_nothing() {
    let rv = Installed::with_project();
    std::fs::create_dir(rv.home.path().join(".claude")).unwrap();
    let (setup, _) = rv.screen(&rv.project(), "setup");
    assert!(setup.contains("rv guards 1 agent") && !setup.contains("nalytics"), "{setup}");
    rv.agent_runs("ls");
    assert!(!rv.home.path().join(".rv2/analytics").exists());
    let (page, _) = rv.screen(&rv.project(), "analytics");
    assert!(page.contains("this build sends nothing"), "{page}");
}
