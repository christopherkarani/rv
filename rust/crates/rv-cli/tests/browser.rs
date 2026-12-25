//! The browser of a box, from the start of `rv claude` to its end. `msb`
//! boots nothing here, and the box's side is a script that says what the real
//! service says; `rv-browser/tests` has the real one.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use std::process::Child;
use std::sync::mpsc::{Receiver, channel};
use std::time::Duration;

use common::world::{World, program, wait_for};
use rv_browser::{Said, Site, Watcher};

/// An agent at work in a box, until it is told to go.
fn at_work() -> (World, Child) {
    let world = World::new().with_browser();
    let folder = world.home.path().canonicalize().unwrap();
    world.agent(&format!("while [ ! -e '{}/go' ]; do sleep 0.05; done", folder.display()));
    let rv = world.start();
    let has_browser = || world.runs().iter().any(|run| run.join(rv_browser::SOCKET).exists());
    wait_for("the box's browser", has_browser);
    (world, rv)
}

fn next(heard: &Receiver<Option<Vec<u8>>>) -> Option<Said> {
    let line = heard.recv_timeout(Duration::from_secs(20)).unwrap();
    line.map(|line| Said::read(&line))
}

fn wait_until(heard: &Receiver<Option<Vec<u8>>>, wanted: impl Fn(&Said) -> bool) -> Said {
    loop {
        let said = next(heard).unwrap();
        if wanted(&said) {
            return said;
        }
    }
}

/// On a Mac this would keep a sign-in with the real Keychain.
#[cfg(target_os = "linux")]
#[test]
fn every_box_has_a_browser() {
    let (world, rv) = at_work();
    let socket = world.runs()[0].join(rv_browser::SOCKET);
    let (hears, heard) = channel();
    let watcher = Watcher::connect(&socket, move |line| _ = hears.send(line)).unwrap();
    let is_signing = |said: &Said| matches!(said, Said::State { is_signing: true, .. });
    let site = Site::parse("staging.shop.com").unwrap();
    assert_eq!(next(&heard), Some(Said::State { is_signing: false, sites: Vec::new() }));
    watcher.share(&site);
    wait_until(&heard, is_signing);
    watcher.say(b"{\"do\": \"done\"}\n");
    // No keyring here, so only this box has it.
    let shared = wait_until(&heard, |said| matches!(said, Said::Shared { .. }));
    assert!(matches!(shared, Said::Shared { lost: Some(_) }), "{shared:?}");
    // What a person cannot do is not passed on.
    watcher.say(b"{\"do\": \"ask\", \"seat\": 1, \"say\": {}}\n");
    watcher.forget(&site);
    wait_until(&heard, |said| matches!(said, Said::Forgot { .. }));

    // An agent on this computer, or a script, is no person.
    for line in ["browser", "browser share shop.com", "browser forget shop.com"] {
        let (said, output) = world.run(line);
        assert_eq!(output.status.code(), Some(1), "{said}");
        assert!(said.contains("needs_a_person"), "{said}");
    }

    std::fs::write(world.home.path().join("go"), "").unwrap();
    let output = rv.wait_with_output().unwrap();
    while next(&heard).is_some() {}
    let said = String::from_utf8(output.stderr).unwrap();
    println!("{said}");
    assert!(output.status.success() && world.runs().is_empty(), "{said}");
    assert!(said.contains("✓ Browser   rv2 browser shows it live"), "{said}");
    assert!(said.contains("✓ Ready     micro-VM · browser"), "{said}");
}

/// It comes when an agent first uses it, so no start waits for it or needs a
/// connection.
#[test]
fn a_box_starts_before_its_browser_is_here() {
    let world = World::new();
    let folder = world.home.path().canonicalize().unwrap();
    program(&folder.join("bin/curl"), "#!/bin/sh\ntouch \"$0.ran\"\nexit 6\n");
    world.agent("echo ran > ran.txt");
    let mut rv = world.rv(&world.shop(""), "claude");
    let path = std::env::var("PATH").unwrap();
    let output = rv.env("PATH", format!("{}/bin:{path}", folder.display())).output().unwrap();
    let said = String::from_utf8(output.stderr).unwrap();
    println!("{said}");
    assert_eq!(world.read("ran.txt"), "ran\n");
    assert!(said.contains("✓ Ready     micro-VM · browser"), "{said}");
    assert!(!folder.join("bin/curl.ran").exists());
    // The box has the folder that it will be in.
    let paths = rv_core::Paths::at(folder.join(".rv2"), &folder);
    assert!(rv_box::fetch::browser(&paths).is_dir() && !rv_box::fetch::has_browser(&paths));
}
