//! `rv box`: the open boxes, and closing them from another window.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use std::path::Path;
use std::process::Command;

use common::terminal::Terminal;
use common::world::{World, wait_for};

fn screen(world: &World, folder: &Path, line: &str) -> (String, String, Option<i32>) {
    let output = world.rv(folder, line).output().unwrap();
    let text = |bytes: Vec<u8>| String::from_utf8(bytes).unwrap();
    (text(output.stdout), text(output.stderr), output.status.code())
}

/// A person's terminal. `None` when an agent runs this test: then nobody may
/// close a box.
fn terminal(world: &World, line: &str) -> Terminal {
    let rv = world.rv(&world.shop(""), line);
    let mut script = Command::new("script");
    script.current_dir(world.shop("")).env("TERM", "xterm");
    script.envs(rv.get_envs().filter_map(|(name, value)| Some((name, value?))));
    Terminal::open(script, &format!("{} {line}", rv.get_program().to_str().unwrap()))
}

#[test]
fn nothing_is_open() {
    let world = World::new();
    let (said, _, code) = screen(&world, &world.shop(""), "box");
    assert_eq!(code, Some(0));
    assert!(said.contains("○ No box is open"), "{said}");
    assert!(said.contains("> Start one: rv claude"), "{said}");
    assert_eq!(screen(&world, &world.shop(""), "box list").0, said);
    assert_eq!(screen(&world, &world.shop(""), "box --json").0, "");
}

/// An open box is listed, an agent may not close it, and a person can: what
/// it wrote comes home, and its own window says who ended it.
#[test]
fn a_box_is_closed_from_another_window() {
    let world = World::new();
    world.agent("echo half > done.txt; touch \"$HOME/works\"; sleep 60");
    let rv = world.start();
    wait_for("the agent", || world.agent_home().join("works").exists());

    let (said, _, _) = screen(&world, world.home.path(), "box");
    assert!(said.contains("rv box  1 open"), "{said}");
    assert!(said.contains("Claude    ~/shop"), "{said}");
    assert!(said.contains("Only a person can close a box"), "{said}");
    let (rows, _, _) = screen(&world, world.home.path(), "box --json");
    let row: serde_json::Value = serde_json::from_str(rows.trim()).unwrap();
    assert_eq!(row["host"], "claude");
    assert!(row["project"].as_str().unwrap().ends_with("/shop"), "{row}");

    // A program is no person, and the box stays.
    let (_, error, code) = screen(&world, &world.shop(""), "box close");
    assert_ne!(code, Some(0), "{error}");
    assert_eq!(world.runs().len(), 1);

    let (shown, code) = terminal(&world, "box close").end();
    if shown.contains("Only a person") {
        // An agent runs this test, and closing is not for it.
        let mut rv = rv;
        let _ = rv.kill();
        let _ = rv.wait();
        return;
    }
    assert_eq!(code, 0, "{shown}");
    assert!(shown.contains("~/shop is closed"), "{shown}");
    assert!(shown.contains("1 file came home"), "{shown}");
    let output = rv.wait_with_output().unwrap();
    let window = String::from_utf8(output.stderr).unwrap();
    assert!(window.contains("closed from another window"), "{window}");
    assert!(window.contains("/resume in the next"), "{window}");
    assert_eq!(world.read("done.txt"), "half\n");
    assert!(world.runs().is_empty());
    // It ended by itself, and only its own rv took it away.
    let asked = std::fs::read_to_string(world.boxes("asked")).unwrap();
    let ends: Vec<_> = asked.lines().rev().take(2).collect();
    assert!(ends[0].starts_with("rm --force rv-"), "{asked}");
    assert!(ends[1].starts_with("stop --quiet --timeout 5 rv-"), "{asked}");
    // The closing window took the word: bare `rv` does not tell it again.
    assert_eq!(world.boxes("away").read_dir().map_or(0, Iterator::count), 0);
    assert_eq!(screen(&world, &world.shop(""), "box --json").0, "");
}
