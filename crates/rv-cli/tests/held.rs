//! `rv held`, after a box brought home what this computer would run.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use std::io::Write as _;
use std::path::Path;
use std::process::Command;
use std::time::Duration;

use common::terminal::Terminal;
use common::world::World;

const HOOK: &str = "#!/bin/sh\nnpm test\n";

/// A project after a box that left a hook and an `.envrc` behind.
fn world() -> World {
    let world = World::new();
    std::fs::write(world.shop(".envrc"), "export A=1\nexport B=2\n").unwrap();
    world.agent(
        "mkdir -p .husky; printf '#!/bin/sh\\nnpm test\\n' > .husky/pre-commit; \
         chmod +x .husky/pre-commit; printf 'export A=1\\nexport B=3\\n' > .envrc",
    );
    let (said, _) = world.run("claude");
    assert!(said.contains("> Let it in after all: rv2 held"), "{said}");
    world
}

fn screen(world: &World, folder: &Path, line: &str) -> String {
    String::from_utf8(world.rv(folder, line).output().unwrap().stdout).unwrap()
}

/// A person's terminal. An agent that runs this test gets the plain list.
fn terminal(world: &World) -> Terminal {
    let rv = world.rv(world.home.path(), "held");
    let mut script = Command::new("script");
    script.current_dir(world.home.path()).env("TERM", "xterm");
    script.envs(rv.get_envs().filter_map(|(name, value)| Some((name, value?))));
    Terminal::open(script, &format!("{} held", rv.get_program().to_str().unwrap()))
}

/// What is typed before a question stands there is no answer to it.
fn press(terminal: &mut Terminal, key: &str) {
    std::thread::sleep(Duration::from_millis(300));
    terminal.input.write_all(key.as_bytes()).unwrap();
}

#[test]
fn a_program_gets_the_rows() {
    let world = world();
    let said = screen(&world, world.home.path(), "held");
    assert!(said.starts_with("rv held  2 files\n"), "{said}");
    assert!(said.contains("○ .envrc                  ~/shop · when you cd into the"), "{said}");
    assert!(said.contains("○ .husky/pre-commit       ~/shop · at every commit"), "{said}");
    assert!(said.contains("Claude · just now\n    ~/.rv2/held/"), "{said}");
    assert!(said.contains("Only a person can let one in"), "{said}");
    let rows = screen(&world, world.home.path(), "held --json");
    let rows: Vec<serde_json::Value> =
        rows.lines().map(|line| serde_json::from_str(line).unwrap()).collect();
    assert_eq!(rows.len(), 2);
    assert_eq!((&rows[0]["path"], &rows[0]["in_project"]), (&".envrc".into(), &"another".into()));
    assert_eq!(rows[1]["in_project"], "nothing");
    assert!(!world.shop(".husky").exists());
}

#[test]
fn a_person_reads_a_file_and_lets_it_in() {
    let world = world();
    let mut terminal = terminal(&world);
    terminal.wait_for_one_of(&["let it in", "Only a person"]);
    if terminal.shown().contains("Only a person") {
        println!("an agent runs this test");
        return;
    }
    // The first one is compared with the person's own.
    press(&mut terminal, "\r");
    terminal.wait_for("− export B=2");
    assert!(terminal.shown().contains("+ export B=3"), "{}", terminal.shown());
    assert!(terminal.shown().contains("next to yours · +1 −1"), "{}", terminal.shown());
    press(&mut terminal, "l");
    terminal.wait_for("Let .envrc into ~/shop?");
    press(&mut terminal, "y");
    terminal.wait_for(".envrc is in ~/shop");
    // The other one is still there, and goes.
    terminal.wait_for("> ○ .husky/pre-commit");
    press(&mut terminal, "x");
    terminal.wait_for("Delete .husky/pre-commit?");
    press(&mut terminal, "y");
    let (shown, code) = terminal.end();
    assert!(shown.contains(".husky/pre-commit is deleted"), "{shown}");
    assert_eq!(code, 0);
    assert_eq!(world.read(".envrc"), "export A=1\nexport B=3\n");
    assert!(!world.shop(".husky").exists());

    let said = screen(&world, &world.shop(""), "held");
    assert!(said.contains("Nothing is kept aside"), "{said}");
    // It is the newest thing that happened in the project.
    let said = screen(&world, &world.shop(""), "undo");
    assert!(said.contains("Undid: rv held · You ran it"), "{said}");
    let log = screen(&world, &world.shop(""), "log");
    assert!(log.contains("You     ✓ let in a file that a box brought"), "{log}");
    assert!(log.contains("undone") && !log.contains("be undone"), "{log}");
    assert_eq!(world.read(".envrc"), "export A=1\nexport B=2\n");
}

#[test]
fn what_a_box_may_not_bring_is_shown_to_the_letter() {
    let world = world();
    let held = screen(&world, world.home.path(), "held --json");
    let hook: serde_json::Value = serde_json::from_str(held.lines().nth(1).unwrap()).unwrap();
    let file = Path::new(hook["file"].as_str().unwrap());
    assert_eq!(std::fs::read_to_string(file).unwrap(), HOOK);
}
