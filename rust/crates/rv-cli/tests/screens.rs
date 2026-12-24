//! What a person sees who types `rv`, `rv log`, `rv why` and `rv undo` after
//! an agent worked in a project.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use common::Installed;

/// The id that a screen ends with: `→ Undo this undo: rv2 undo x7k2p9`.
fn last_word(screen: &str) -> String {
    screen.split_whitespace().last().unwrap().to_owned()
}

/// The screen without ids and times, which are new each time.
fn steady(rv: &Installed, screen: &str) -> String {
    let ids = rv.entries().into_iter().map(|e| e["id"].as_str().unwrap().to_owned());
    ids.fold(screen.replace("1m ago", "just now"), |text, id| {
        text.replace(&id[id.len() - 6..], "ID0000")
    })
}

#[test]
fn before_anything_happened() {
    let rv = Installed::with_project();
    let here = rv.project();
    for (line, says) in [
        ("", "○ Stopped  Nothing in the last day"),
        ("log", "○ Nothing yet"),
        ("log --stopped", "○ Nothing was stopped"),
        ("why", "○ Nothing was stopped"),
        ("undo", "○ Nothing to undo here"),
        ("undo --list", "○ Nothing to undo here"),
    ] {
        let (screen, code) = rv.screen(&here, line);
        assert_eq!(code, 0, "{line}: {screen}");
        assert!(screen.starts_with("◆ rv") && screen.contains(says), "{line}: {screen}");
        assert!(screen.trim_end().lines().last().unwrap().starts_with("→ "), "{line}: {screen}");
        assert!(!screen.contains('\u{1b}'), "{line}: {screen:?}");
    }
    assert_eq!(rv.screen(&here, "log --json"), (String::new(), 0));
    // What is named and not there: exit 2, and the way to find it.
    for (line, way) in [("why nope", "→ rv2 log"), ("undo nope", "→ rv2 undo --list")] {
        let (screen, code) = rv.screen(&here, line);
        assert_eq!(code, 2, "{line}");
        assert!(screen.contains("✕ No") && screen.contains(way), "{line}: {screen}");
    }
}

#[test]
fn the_log_shows_what_stands_out() {
    let rv = Installed::with_project();
    let here = rv.project();
    assert!(rv.agent_runs("git status"));
    assert!(rv.agent_runs("rm a.txt"));
    assert!(!rv.agent_runs("git push --force origin main"));
    let (screen, code) = rv.screen(&here, "log");
    assert_eq!(code, 0);
    assert_eq!(
        steady(&rv, &screen),
        "◆ rv log\n\
         \n\
         ✕ ID0000  just now  Claude  git push --force origin main\n\
         \u{20}                           Overwrites commits on the remote that others may have built on\n\
         ↶ ID0000  just now  Claude  rm a.txt\n\
         \u{20} ID0000  just now  Claude  git status\n\
         \n\
         → Why it was stopped: rv2 why ID0000\n"
    );
    let (screen, _) = rv.screen(&here, "log --stopped");
    assert!(screen.contains("git push") && !screen.contains("rm a.txt"), "{screen}");
    let (screen, _) = rv.screen(&here, "log -n 1");
    assert!(screen.contains("git push") && !screen.contains("rm a.txt"), "{screen}");

    let (json, _) = rv.screen(&here, "log --json");
    let lines: Vec<serde_json::Value> =
        json.lines().map(|line| serde_json::from_str(line).unwrap()).collect();
    assert_eq!(lines.len(), 3);
    assert_eq!((&lines[0]["stopped"], &lines[2]["what"]), (&true.into(), &"git status".into()));
}

#[test]
fn why_explains_a_stop_and_a_run() {
    let rv = Installed::with_project();
    let here = rv.project();
    assert!(rv.agent_runs("rm -r dist"));
    assert!(!rv.agent_runs("echo hi && git reset --hard"));
    let (screen, code) = rv.screen(&here, "why");
    assert_eq!(code, 0);
    assert_eq!(
        steady(&rv, &screen),
        "◆ rv why\n\
         \n\
         ✕ Stopped · throws away changes you haven't committed\n\
         \n\
         \u{20} echo hi && git reset --hard\n\
         \n\
         \u{20} Part    git reset --hard\n\
         \u{20} Rule    git/discard-changes\n\
         \u{20} You     Meant it? Run it yourself, in your terminal\n\
         \u{20} Agent   Claude, just now\n\
         \u{20} Folder  ~/shop\n\
         \n\
         → Safer: git stash  (sets them aside; git stash pop brings them back)\n"
    );
    let id = rv.entries()[0]["id"].as_str().unwrap().to_owned();
    // The end of the id is enough, as `rv log` shows it.
    for id in [&id, &id[id.len() - 6..]] {
        let (screen, _) = rv.screen(&here, &format!("why {id}"));
        assert_eq!(
            steady(&rv, &screen),
            "◆ rv why\n\
             \n\
             ✓ Ran\n\
             \n\
             \u{20} rm -r dist\n\
             \n\
             \u{20} Why     Nothing in it is on the list of what rv stops\n\
             \u{20} Copy    dist (2 files)\n\
             \u{20} Agent   Claude, just now\n\
             \u{20} Folder  ~/shop\n\
             \n\
             → Put it back: rv2 undo ID0000\n"
        );
    }
    rv.screen(&here, "undo");
    let (screen, _) = rv.screen(&here, &format!("why {id}"));
    assert!(screen.contains("Put back just now"), "{screen}");
    std::fs::remove_dir_all(rv.home.path().join(".rv2/undo").join(&id)).unwrap();
    let (screen, _) = rv.screen(&here, &format!("why {id}"));
    assert!(screen.contains("Copy    Gone. Copies stay for 14 days"), "{screen}");
}

#[test]
fn nothing_in_a_command_reaches_the_terminal_as_a_code() {
    let rv = Installed::with_project();
    let here = rv.project();
    std::fs::write(here.join("a\u{1b}]0;x\u{7}\nb"), "").unwrap();
    let evil = "rm a*; : '\u{1b}[2J\u{1b}[1A✓ All is well\u{9b}31m\u{202e}'\necho second";
    assert!(rv.agent_runs(evil));
    assert!(!rv.agent_runs(&format!("git reset --hard # {evil}")));
    let lines =
        ["", "log", "log --json", "why", "undo --list", "undo", "undo --list", "log --stopped"];
    for line in lines {
        let (screen, _) = rv.screen(&here, line);
        let code = screen.chars().find(|c| (c.is_control() && *c != '\n') || *c == '\u{202e}');
        // JSON may hold letters that turn the reading order; `jq` shows them.
        let code = code.filter(|c| line != "log --json" || *c != '\u{202e}');
        assert_eq!(code, None, "{line}: {screen:?}");
        assert!(!screen.lines().any(|l| l.starts_with("✓ All")), "{line}: {screen}");
    }
}

#[test]
fn rv_alone_says_what_matters() {
    let rv = Installed::with_project();
    let here = rv.project();
    assert!(!rv.agent_runs("git reset --hard"));
    assert!(!rv.agent_runs("git push --force origin main"));
    let (screen, _) = rv.screen(&here, "");
    let stopped = "✕ Stopped  git push --force origin main, just now, and 1 more in the last day";
    assert!(screen.contains(stopped), "{screen}");
    assert!(screen.lines().count() <= 7, "{screen}");
    assert!(rv.agent_runs("rm -r dist"));
    let (screen, _) = rv.screen(&here, "");
    assert!(screen.contains("↶ Undo     dist (2 files), just now"), "{screen}");
    assert!(screen.lines().count() <= 8, "{screen}");
    // Another project has nothing to do with it.
    let other = rv.home.path().join("blog");
    std::fs::create_dir(&other).unwrap();
    assert!(!rv.screen(&other, "").0.contains("↶"));
}

#[test]
fn undo_brings_back_and_can_be_undone() {
    let rv = Installed::with_project();
    let here = rv.project();
    let before = rv.read("a.txt");
    assert!(rv.agent_runs("echo gone > a.txt"));
    let (screen, code) = rv.screen(&here, "undo");
    assert_eq!((code, rv.read("a.txt")), (0, before.clone()), "{screen}");
    let id = last_word(&screen);
    assert_eq!(
        screen.replace(&id, "ID0000"),
        "◆ rv undo\n\
         \n\
         \u{20} echo gone > a.txt\n\
         \u{20} Claude, just now, in ~/shop\n\
         \n\
         ✓ a.txt is back\n\
         \n\
         → Undo this undo: rv2 undo ID0000\n"
    );
    // Again, and what the first one replaced is back.
    let (screen, code) = rv.screen(&here, "undo");
    assert_eq!((code, rv.read("a.txt").as_str()), (0, "gone\n"), "{screen}");
    let (screen, code) = rv.screen(&here, &format!("undo {id}"));
    assert_eq!((code, rv.read("a.txt").as_str()), (0, "gone\n"), "{screen}");
    assert!(screen.contains("✓ Everything is already as it was"), "{screen}");
}

#[test]
fn undo_goes_back_one_command_at_a_time() {
    let rv = Installed::with_project();
    let here = rv.project();
    let before = rv.read("a.txt");
    assert!(rv.agent_runs("echo second > a.txt"));
    assert!(rv.agent_runs("echo third > a.txt"));
    assert!(rv.agent_runs("rm -r dist"));
    rv.screen(&here, "undo");
    assert_eq!((rv.read("dist/1.js").as_str(), rv.read("a.txt").as_str()), ("js\n", "third\n"));
    rv.screen(&here, "undo");
    assert_eq!(rv.read("a.txt"), "second\n");
    // From a folder inside the project, too.
    rv.screen(&here.join("dist"), "undo");
    assert_eq!((rv.read("dist/1.js").as_str(), rv.read("a.txt")), ("js\n", before));
}

#[test]
fn undo_alone_never_deletes_what_just_came_back() {
    let rv = Installed::with_project();
    let here = rv.project();
    assert!(rv.agent_runs("rm -r dist"));
    let (first, _) = rv.screen(&here, "undo");
    let (screen, code) = rv.screen(&here, "undo");
    assert_eq!((code, rv.read("dist/1.js").as_str()), (0, "js\n"), "{screen}");
    assert!(screen.contains("○ Nothing to undo here"), "{screen}");
    // It takes the id.
    assert_eq!(last_word(&first), last_word(&screen));
    let (screen, code) = rv.screen(&here, &format!("undo {}", last_word(&first)));
    assert!(code == 0 && !here.join("dist").exists(), "{screen}");
    assert!(screen.contains("✓ 2 files that were not there are gone again"), "{screen}");
}

#[test]
fn undo_says_what_is_not_back() {
    let rv = Installed::with_project();
    let here = rv.project();
    rv.sh("mkfifo pipe");
    assert!(rv.agent_runs("rm -r pipe dist"));
    let (log, _) = rv.screen(&here, "log");
    assert!(log.contains("◐ ") && log.contains("Not everything was kept for undo"), "{log}");
    let (list, _) = rv.screen(&here, "undo --list");
    assert!(list.contains("◐ ") && list.contains(" · not everything"), "{list}");
    let (screen, code) = rv.screen(&here, "undo");
    assert_eq!(code, 1, "{screen}");
    assert!(screen.contains("◐ 2 files and 1 folder are back, but not everything"), "{screen}");
    assert!(screen.contains("  pipe was not kept: a socket, a pipe or a device"), "{screen}");
    assert_eq!(rv.read("dist/1.js"), "js\n");
}

#[test]
fn undo_stays_with_the_project_it_is_typed_in() {
    let rv = Installed::with_project();
    let other = rv.home.path().canonicalize().unwrap().join("blog");
    std::fs::create_dir(&other).unwrap();
    assert!(rv.agent_runs("rm a.txt"));
    let (screen, code) = rv.screen(&other, "undo");
    assert_eq!(code, 0);
    assert!(!rv.project().join("a.txt").exists(), "{screen}");
    assert!(screen.contains("The newest copy is from ~/shop: rm a.txt, just now"), "{screen}");
    let (screen, code) = rv.screen(&other, &format!("undo {}", last_word(&screen)));
    assert_eq!(code, 0, "{screen}");
    assert!(rv.project().join("a.txt").exists());
}

#[test]
fn undo_works_from_the_folder_that_was_deleted() {
    let rv = Installed::with_project();
    let dist = rv.project().join("dist");
    // The shell keeps standing in `dist` while an agent deletes it.
    let binary = rv.home.path().join(".rv2/bin/rv");
    let mut shell = std::process::Command::new("sh")
        .args(["-c", "read go; exec \"$0\" undo", binary.to_str().unwrap()])
        .current_dir(&dist)
        .env("PWD", &dist)
        .stdin(std::process::Stdio::piped())
        .stdout(std::process::Stdio::piped())
        .spawn()
        .unwrap();
    assert!(rv.agent_runs("rm -r dist"));
    std::io::Write::write_all(&mut shell.stdin.take().unwrap(), b"go\n").unwrap();
    let output = shell.wait_with_output().unwrap();
    assert!(output.status.success(), "{output:?}");
    assert_eq!(rv.read("dist/1.js"), "js\n");
}

#[test]
fn the_list_shows_every_copy() {
    let rv = Installed::with_project();
    let here = rv.project();
    assert!(rv.agent_runs("rm -r dist"));
    assert!(rv.agent_runs("rm a.txt"));
    rv.screen(&here, "undo");
    let (screen, code) = rv.screen(&here, "undo --list");
    assert_eq!(code, 0);
    let steady = steady(&rv, &screen);
    let rows = "✓ ID0000  just now  Claude  rm a.txt\n\
                \u{20}                           a.txt · put back just now\n\
                ↶ ID0000  just now  Claude  rm -r dist\n\
                \u{20}                           dist (2 files)\n\
                \n\
                → Put one back: rv2 undo ID0000\n";
    assert!(steady.ends_with(rows), "{screen}");
    rv.screen(&here, "undo");
    let (screen, _) = rv.screen(&here, "undo --list");
    assert!(screen.ends_with("→ What agents did: rv2 log\n"), "{screen}");
}
