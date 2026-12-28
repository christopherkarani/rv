//! `rv term` in a real terminal, beside agents that work.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use std::io::Write as _;
use std::process::{Command, Stdio};
use std::time::Duration;

use common::terminal::Terminal;
use common::world::{World, program, sh, wait_for};

fn terminal(world: &World) -> Terminal {
    let rv = world.rv(&world.shop(""), "term");
    let mut script = Command::new("script");
    script.current_dir(world.shop("")).env("TERM", "xterm");
    script.envs(rv.get_envs().filter_map(|(name, value)| Some((name, value?))));
    let line = format!("stty rows 40 cols 100; {} term", rv.get_program().to_str().unwrap());
    Terminal::open(script, &line)
}

/// What an agent right on this computer asks rv.
fn asks(world: &World, command: &str) {
    let call = serde_json::json!({
        "session_id": "s1", "cwd": world.shop(""), "hook_event_name": "PreToolUse",
        "tool_name": "Bash", "tool_input": { "command": command },
    });
    let mut hook = world.rv(&world.shop(""), "hook claude");
    let mut hook = hook.stdin(Stdio::piped()).spawn().unwrap();
    write!(hook.stdin.take().unwrap(), "{call}").unwrap();
    assert!(hook.wait().unwrap().success());
}

fn press(terminal: &mut Terminal, key: &str) {
    std::thread::sleep(Duration::from_millis(300));
    terminal.input.write_all(key.as_bytes()).unwrap();
}

#[test]
fn what_an_agent_does_arrives_and_can_be_put_back() {
    let world = World::new();
    let mut terminal = terminal(&world);
    terminal.wait_for("Nothing is running.");
    asks(&world, "npm test");
    terminal.wait_for("One agent is working.");
    terminal.wait_for("Running the tests");
    asks(&world, "rm a.txt");
    sh(&world.shop(""), "rm a.txt");
    terminal.wait_for("Removed a.txt");
    press(&mut terminal, "\t");
    terminal.wait_for("1 file can come back");
    press(&mut terminal, "u");
    terminal.wait_for("Put it back?");
    assert_eq!(world.read("a.txt"), "", "a preview changes nothing");
    press(&mut terminal, "\r");
    terminal.wait_for("1 file is back");
    assert_eq!(world.read("a.txt"), "one\n");
    // The same key undoes that.
    press(&mut terminal, "u");
    terminal.wait_for("Undo that?");
    press(&mut terminal, "\r");
    terminal.wait_for("It is as it was before the undo");
    assert_eq!(world.read("a.txt"), "");
    press(&mut terminal, "q");
    let (shown, code) = terminal.end();
    assert_eq!(code, 0);
    assert!(shown.ends_with("\u{1b}[?1049l"), "the window is given back: {shown:?}");
}

/// What Claude tells rv beside its commands.
fn tells(world: &World, event: &serde_json::Value) {
    let mut told = serde_json::json!({ "session_id": "s1", "cwd": world.shop("") });
    told.as_object_mut().unwrap().extend(event.as_object().unwrap().clone());
    let mut hear = world.rv(&world.shop(""), "hear claude");
    let mut hear = hear.stdin(Stdio::piped()).spawn().unwrap();
    write!(hear.stdin.take().unwrap(), "{told}").unwrap();
    assert!(hear.wait().unwrap().success());
}

#[test]
fn what_a_person_asked_is_the_name_of_the_job() {
    let world = World::new();
    let mut terminal = terminal(&world);
    terminal.wait_for("Nothing is running.");
    let asked = "make the page blue. leave the rest";
    tells(&world, &serde_json::json!({ "hook_event_name": "UserPromptSubmit", "prompt": asked }));
    terminal.wait_for("make the page blue");
    asks(&world, "npm test");
    terminal.wait_for("Running the tests");
    let says = "## Done\n\n- Another line of it.\n\nIt is blue. Should the links be blue too, or stay as they are?";
    tells(
        &world,
        &serde_json::json!({ "hook_event_name": "Stop", "last_assistant_message": says }),
    );
    terminal.wait_for("Claude waits for you.");
    // The answer comes first, with its question, and then how it went.
    press(&mut terminal, "\r");
    terminal.wait_for("Another line of it.");
    terminal.wait_for("Answer in its own window.");
    press(&mut terminal, "\r");
    terminal.wait_for("Stopped to ask you something");
    press(&mut terminal, "q");
    assert_eq!(terminal.end().1, 0);
    // The next look knows when this one was.
    assert!(world.home.path().join(".rv/term.json").exists());
}

#[test]
fn an_agent_in_a_box_is_seen_at_work() {
    let world = World::new();
    // Not `git reset --hard`: this project is in a temporary folder, where Git
    // may throw changes away.
    world.agent(
        "ask() { printf '{\"session_id\":\"b\",\"cwd\":\"%s\",\"hook_event_name\":\"PreToolUse\",\
         \"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"%s\"}}' \"$PWD\" \"$1\" \
         | \"$HOME/.rv/bin/rv\" hook claude > /dev/null; }; \
         ask 'npm run build'; echo new > new.txt; ask 'git push --force'; \
         while [ ! -f \"$HOME/go\" ]; do sleep 0.1; done",
    );
    let mut terminal = terminal(&world);
    terminal.wait_for("Nothing is running.");
    let mut agent = world.start();
    terminal.wait_for("1 stopped");
    // Counted while it works, and nothing is home yet.
    terminal.wait_for("1 file");
    assert!(!world.shop("new.txt").exists());
    std::fs::write(world.boxes("home/claude/go"), "").unwrap();
    assert!(agent.wait().unwrap().success());
    terminal.wait_for("Nothing is running.");
    wait_for("the file", || world.shop("new.txt").exists());
    press(&mut terminal, "\r");
    terminal.wait_for("The box ended, 1 file came home");
    press(&mut terminal, "\u{3}");
    assert_eq!(terminal.end().1, 0);
}

#[test]
fn it_is_for_a_person() {
    let world = World::new();
    let (said, output) = world.run("term");
    assert!(!output.status.success());
    assert!(said.contains("open rv term"), "{said}");
}

#[test]
#[cfg_attr(target_os = "macos", ignore = "it would open a window of whoever runs this")]
fn the_browser_of_a_box_opens_beside_it() {
    let world = World::new().with_browser();
    program(&world.home.path().join("bin/xdg-open"), "#!/bin/sh\necho \"$1\" > \"$0.asked\"\n");
    world.agent("while [ ! -f \"$HOME/go\" ]; do sleep 0.1; done");
    let mut agent = world.start();
    let mut terminal = terminal(&world);
    terminal.wait_for("its browser");
    press(&mut terminal, "b");
    terminal.wait_for("Its browser is open in a window of yours.");
    let asked = std::fs::read_to_string(world.home.path().join("bin/xdg-open.asked")).unwrap();
    assert!(asked.starts_with("http://127.0.0.1:"), "{asked}");
    press(&mut terminal, "q");
    assert_eq!(terminal.end().1, 0);
    // The agent goes on without its watcher.
    assert!(agent.try_wait().unwrap().is_none());
    std::fs::write(world.boxes("home/claude/go"), "").unwrap();
    assert!(agent.wait().unwrap().success());
}
