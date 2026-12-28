//! What a person sees who types `rv`, `rv log`, `rv why` and `rv undo` after
//! an agent worked in a project.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use common::Installed;

/// The id that a screen ends with: `> Undo this undo: rv undo x7k2p9`.
fn last_word(screen: &str) -> String {
    screen.split_whitespace().last().unwrap().to_owned()
}

/// The screen without ids and times, which are new each time.
fn steady(rv: &Installed, screen: &str) -> String {
    let ids = rv.entries().into_iter().map(|e| e["id"].as_str().unwrap().to_owned());
    let screen = ids.fold(screen.replace("1m ago", "just now"), |text, id| {
        text.replace(&id[id.len() - 6..], "ID0000")
    });
    // `14:32`
    let words = screen.split(' ').map(|word| {
        let is_time = word.len() == 5 && word.is_char_boundary(2) && word.get(2..3) == Some(":");
        if is_time { "HH:MM" } else { word }
    });
    words.collect::<Vec<_>>().join(" ")
}

#[test]
fn before_anything_happened() {
    let rv = Installed::with_project();
    let here = rv.project();
    for (line, says) in [
        ("", "Today     nothing yet"),
        ("log", "○ Nothing yet"),
        ("log --stopped", "○ Nothing was stopped"),
        ("why", "○ Nothing was stopped"),
        ("undo", "○ Nothing to undo here"),
        ("undo --list", "○ Nothing to undo here"),
    ] {
        let (screen, code) = rv.screen(&here, line);
        assert_eq!(code, 0, "{line}: {screen}");
        assert!(
            screen.starts_with(if line == "undo" { "○" } else { "rv" }) && screen.contains(says),
            "{line}: {screen}"
        );
        assert!(screen.trim_end().lines().last().unwrap().starts_with("> "), "{line}: {screen}");
        assert!(!screen.contains('\u{1b}'), "{line}: {screen:?}");
    }
    assert_eq!(rv.screen(&here, "log --json"), (String::new(), 0));
    // What is named and not there: exit 2, and the way to find it.
    for (line, way) in [("why nope", "rv log"), ("undo nope", "rv undo --list")] {
        let (screen, code) = rv.screen(&here, line);
        assert_eq!(code, 2, "{line}");
        assert!(
            screen.contains("\"reason\": \"not_found\"") && screen.contains(way),
            "{line}: {screen}"
        );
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
        "rv log  2 ran · 1 stopped · 1 can come back\n\
         \n\
         \u{20} Today\n\
         \u{20} ID0000  HH:MM  Claude  ✕ git push --force origin main\n\
         \u{20} ID0000  HH:MM  Claude  ↶ rm a.txt  1 file kept\n\
         \u{20} ID0000  HH:MM  Claude    git status\n\
         \n\
         > Why it was stopped: rv why ID0000\n"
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
        "rv why  STOPPED  Claude · just now · ~/shop\n\
         \n\
         \u{20}   echo hi && git reset --hard\n\
         \u{20}   Throws away changes you haven't committed.\n\
         \n\
         \u{20} Part      git reset --hard\n\
         \u{20} Safer     git stash\n\
         \u{20}           sets them aside; git stash pop brings them back\n\
         \u{20} Meant it? Run it yourself, in your terminal.\n\
         \u{20} Rule      git/discard-changes\n\
         \n\
         > Every stop: rv log --stopped\n"
    );
    let id = rv.entries()[0]["id"].as_str().unwrap().to_owned();
    // The end of the id is enough, as `rv log` shows it.
    for id in [&id, &id[id.len() - 6..]] {
        let (screen, _) = rv.screen(&here, &format!("why {id}"));
        assert_eq!(
            steady(&rv, &screen),
            "rv why  RAN  Claude · just now · ~/shop\n\
             \n\
             \u{20} rm -r dist\n\
             \n\
             \u{20} Why       Nothing in it is on the list of what rv stops.\n\
             \u{20} Kept      dist (2 files)\n\
             \n\
             > Put it back: rv undo ID0000\n"
        );
    }
    rv.screen(&here, "undo");
    let (screen, _) = rv.screen(&here, &format!("why {id}"));
    assert!(screen.contains("Put back  just now"), "{screen}");
    std::fs::remove_dir_all(rv.home.path().join(".rv/undo").join(&id)).unwrap();
    let (screen, _) = rv.screen(&here, &format!("why {id}"));
    assert!(screen.contains("Kept      Gone. Copies stay for 14 days"), "{screen}");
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
    std::fs::create_dir(rv.home.path().join(".claude")).unwrap();
    assert_eq!(rv.screen(&here, "setup").1, 0);
    assert!(!rv.agent_runs("git reset --hard"));
    assert!(!rv.agent_runs("git push --force origin main"));
    assert!(rv.agent_runs("rm -r dist"));
    let (screen, _) = rv.screen(&here, "");
    assert_eq!(
        steady(&rv, &screen),
        "rv  ~/shop\n\
         \n\
         \u{20} Guarding  Claude\n\
         \u{20} Today     1 command ran · 2 stopped · 1 can come back\n\
         \n\
         \u{20}   git push --force origin main  Claude · just now\n\
         \u{20}   Overwrites commits on the remote that others may have built on.\n\
         \n\
         > See why: rv why\n"
    );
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
        "✓ a.txt is back  just now\n\
         \u{20} Undid: echo gone > a.txt · Claude ran it, in ~/shop\n\
         \n\
         > Undo this undo: rv undo ID0000\n"
    );
    // Typed again it does no damage. What the first one replaced takes its id.
    let (screen, code) = rv.screen(&here, "undo");
    assert_eq!((code, rv.read("a.txt")), (0, before), "{screen}");
    assert!(screen.contains("○ Nothing to undo here"), "{screen}");
    assert_eq!(last_word(&screen), id);
    let (screen, code) = rv.screen(&here, &format!("undo {id}"));
    assert_eq!((code, rv.read("a.txt").as_str()), (0, "gone\n"), "{screen}");
    let (screen, code) = rv.screen(&here, &format!("undo {id}"));
    assert_eq!((code, rv.read("a.txt").as_str()), (0, "gone\n"), "{screen}");
    assert!(screen.contains("✓ Everything is already as it was"), "{screen}");
}

/// An agent that types it twice must not take back what nobody asked about.
#[test]
fn undo_typed_again_only_says_what_is_next() {
    let rv = Installed::with_project();
    let here = rv.project();
    let before = rv.read("a.txt");
    assert!(rv.agent_runs("echo second > a.txt"));
    assert!(rv.agent_runs("rm -r dist"));
    rv.screen(&here, "undo");
    assert_eq!((rv.read("dist/1.js").as_str(), rv.read("a.txt").as_str()), ("js\n", "second\n"));
    // From a folder inside the project, too.
    for from in [&here, &here.join("dist")] {
        let (screen, code) = rv.screen(from, "undo");
        assert_eq!((code, rv.read("a.txt").as_str()), (1, "second\n"), "{screen}");
        assert_eq!(
            screen.replace(&last_word(&screen), "ID0000"),
            "○ Nothing was undone this time\n\
             \u{20} The last undo is done already. Next would be: echo second > a.txt, just now\n\
             \u{20} Brings back\n\
             \u{20}   a.txt\n\
             \u{20}   + 1 file goes back to how it was   what is there now is kept too\n\
             \n\
             > Undo that too: rv undo ID0000\n"
        );
    }
    let (screen, _) = rv.screen(&here, "undo");
    let (screen, code) = rv.screen(&here, &format!("undo {}", last_word(&screen)));
    assert_eq!((code, rv.read("a.txt")), (0, before), "{screen}");
    // A new command is undone at once again.
    assert!(rv.agent_runs("rm -r dist"));
    let (screen, code) = rv.screen(&here, "undo");
    assert_eq!((code, rv.read("dist/1.js").as_str()), (0, "js\n"), "{screen}");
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
    assert!(screen.contains("✓ dist is gone again  2 files"), "{screen}");
}

#[test]
fn undo_says_what_is_not_back() {
    let rv = Installed::with_project();
    let here = rv.project();
    rv.sh("mkfifo pipe");
    assert!(rv.agent_runs("rm -r pipe dist"));
    let (log, _) = rv.screen(&here, "log");
    assert!(log.contains("◐ rm -r pipe dist  not all of it kept"), "{log}");
    let (list, _) = rv.screen(&here, "undo --list");
    assert!(list.contains("◐ ") && list.contains(" · not everything"), "{list}");
    let (screen, code) = rv.screen(&here, "undo");
    assert_eq!(code, 1, "{screen}");
    assert!(screen.contains("◐ 2 files and 1 folder are back, but not everything"), "{screen}");
    assert!(screen.contains("  pipe was not kept: a socket, a pipe or a device"), "{screen}");
    assert_eq!(rv.read("dist/1.js"), "js\n");
}

#[test]
fn a_delete_without_a_name_comes_back() {
    let rv = Installed::with_project();
    let here = rv.project();
    let deletes = "OUT=$(cat out.txt); rm -r \"$OUT\"";
    rv.sh("echo dist > out.txt");
    assert!(rv.agent_runs("echo second > a.txt"));
    assert!(rv.agent_runs(deletes) && !here.join("dist").exists());
    let (log, _) = rv.screen(&here, "log");
    assert!(log.contains(&format!("{deletes}  2 files kept")), "{log}");
    // The agent went on working. That stays.
    rv.sh("echo third > a.txt; echo new > new.txt");
    let (screen, code) = rv.screen(&here, "undo");
    assert!(code == 0 && screen.contains("✓ dist is back  2 files, just now"), "{screen}");
    assert!(screen.contains("  The command did not say what it deletes"), "{screen}");
    assert_eq!((rv.read("dist/1.js").as_str(), rv.read("a.txt").as_str()), ("js\n", "third\n"));
    assert_eq!(rv.read("new.txt"), "new\n");
    let (next, _) = rv.screen(&here, "undo");
    let (screen, code) = rv.screen(&here, &format!("undo {}", last_word(&next)));
    assert!(code == 0 && screen.contains("✓ a.txt is back"), "{screen}");
}

#[test]
fn a_delete_without_a_copy_is_told() {
    let rv = Installed::with_project();
    let here = rv.project();
    let deletes = "OUT=$(cat out.txt); rm -r \"$OUT\"";
    let blog = here.parent().unwrap().join("blog");
    rv.sh("echo ../blog > out.txt; mkdir ../blog; touch ../blog/1.md");
    assert!(rv.agent_runs("echo second > a.txt"));
    assert!(rv.agent_runs(deletes) && !blog.exists());
    let (log, _) = rv.screen(&here, "log");
    assert!(log.contains(&format!("◐ {deletes}  no copy")), "{log}");
    let id = rv.entries().last().unwrap()["id"].as_str().unwrap().to_owned();
    let (why, _) = rv.screen(&here, &format!("why {id}"));
    assert!(why.contains("Kept      The project, in case. Nothing of it is gone"), "{why}");
    let (one, code) = rv.screen(&here, &format!("undo {id}"));
    assert!(code == 0 && one.contains("○ Nothing of this project is gone"), "{one}");
    // Not the older one in its place, unless somebody asks for that.
    let (list, _) = rv.screen(&here, "undo --list");
    assert!(list.contains(deletes) && list.contains("echo second > a.txt"), "{list}");
    let (screen, code) = rv.screen(&here, "undo");
    assert_eq!((code, rv.read("a.txt").as_str()), (1, "second\n"), "{screen}");
    assert!(screen.contains("◐ The newest command here has no copy"), "{screen}");
    let (screen, code) = rv.screen(&here, &format!("undo {}", last_word(&screen)));
    assert!(code == 0 && rv.read("a.txt") != "second\n", "{screen}");
    // It is known now, and what comes next is as always.
    assert!(rv.agent_runs("echo third > a.txt"));
    let (screen, code) = rv.screen(&here, "undo");
    assert!(code == 0 && screen.contains("✓ a.txt is back"), "{screen}");

    rv.sh("mkdir ../blog");
    assert!(rv.agent_runs(deletes));
    rv.sh("rm -rf ~/.rv/undo");
    let (screen, code) = rv.screen(&here, "undo");
    assert!(code == 0 && screen.contains("○ Nothing to undo here"), "{screen}");
    assert!(screen.contains(&format!("has no copy: {deletes}, just now")), "{screen}");
    // Another folder has nothing to do with it.
    let (screen, _) = rv.screen(rv.home.path(), "undo");
    assert!(screen.contains("○ Nothing to undo here"), "{screen}");
}

#[test]
fn a_copy_that_could_not_be_written_is_told() {
    let rv = Installed::with_project();
    let here = rv.project();
    rv.sh("rm -rf ~/.rv/undo && touch ~/.rv/undo");
    assert!(rv.agent_runs("rm -r dist") && !here.join("dist").exists());
    let (log, _) = rv.screen(&here, "log");
    assert!(log.contains("◐ rm -r dist  no copy"), "{log}");
    let id = rv.entries()[0]["id"].as_str().unwrap().to_owned();
    let (why, _) = rv.screen(&here, &format!("why {id}"));
    assert!(why.contains("Kept      No copy. rv could not write one."), "{why}");
    assert!(why.ends_with("rv doctor\n"), "{why}");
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
    let binary = rv.home.path().join(".rv/bin/rv");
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
    let rows = "\u{20} ✓ ID0000  just now   Claude   rm a.txt  1 file\n\
                \u{20}                                 a.txt · put back just now\n\
                \u{20} ↶ ID0000  just now   Claude   rm -r dist  2 files\n\
                \u{20}                                 dist (2 files)\n\
                \n\
                > Put one back: rv undo ID0000\n";
    assert!(steady.ends_with(rows), "{screen}");
    rv.screen(&here, &format!("undo {}", last_word(&screen)));
    let (screen, _) = rv.screen(&here, "undo --list");
    assert!(screen.ends_with("> See what agents did: rv log\n"), "{screen}");
}

/// A typo ends with what was probably meant, for a program to read.
#[test]
fn a_typo_says_what_was_meant() {
    let rv = Installed::with_project();
    let here = rv.project();
    let (screen, code) = rv.screen(&here, "protcet terraform");
    assert_eq!(code, 64, "{screen}");
    let said: serde_json::Value = serde_json::from_str(&screen).unwrap();
    assert_eq!(
        said,
        serde_json::json!({
            "status": "error",
            "reason": "unknown_command",
            "message": "There is no command called protcet.",
            "next": [{
                "say": "Did you mean protect?",
                "command": "rv protect terraform",
                "needs_you": false,
            }],
        })
    );
    // Nothing was turned on.
    assert!(!rv.home.path().join(".rv/config.json").exists());
    for (line, message) in [
        ("frobnicate", "There is no command called frobnicate."),
        ("keys ad X", "rv keys has no ad."),
        ("undo --lsit", "rv undo has no option --lsit."),
        ("packs", "There is no command called packs."),
        ("observe", "There is no command called observe."),
        ("help frobnicate", "There is no command called frobnicate."),
    ] {
        let (screen, code) = rv.screen(&here, line);
        let said: serde_json::Value = serde_json::from_str(&screen).unwrap();
        assert_eq!((code, &said["message"]), (64, &message.into()), "{line}");
    }
}

/// What other tools and the Swift rv call things.
#[test]
fn a_word_from_elsewhere_leads_somewhere() {
    let rv = Installed::with_project();
    let here = rv.project();
    let home = rv.screen(&here, "");
    assert_eq!(rv.screen(&here, "status"), home);
    assert!(home.0.contains("Today"), "{}", home.0);
    assert_eq!(rv.screen(&here, "version"), rv.screen(&here, "--version"));
    assert_eq!(rv.screen(&here, "keys list"), rv.screen(&here, "keys"));
    assert_eq!(rv.screen(&here, "mcp list"), rv.screen(&here, "mcp"));
    // What the Swift rv had for boxes is a word of its own now.
    assert_eq!(rv.screen(&here, "box list"), rv.screen(&here, "box"));
    for (word, command) in [
        ("packs", "rv protect"),
        ("secrets", "rv keys"),
        // A guess that is far from what was typed is worse than none.
        ("observe", "rv --help"),
        ("unlock", "rv --help"),
        ("satus", "rv"),
        // The nearest word, not the first that is a little like it.
        ("undoo", "rv undo"),
        ("docter", "rv doctor"),
        ("hlp", "rv --help"),
        ("keys ad", "rv keys add"),
    ] {
        let (screen, code) = rv.screen(&here, word);
        let said: serde_json::Value = serde_json::from_str(&screen).unwrap();
        assert_eq!((code, &said["next"][0]["command"]), (64, &command.into()), "{word}");
    }
}

#[test]
fn a_script_gets_the_answers_as_data() {
    let rv = Installed::with_project();
    let here = rv.project();
    assert!(rv.agent_runs("rm -r dist"));
    assert!(!rv.agent_runs("git push --force origin main"));
    let json = |line: &str| -> Vec<serde_json::Value> {
        let (screen, _) = rv.screen(&here, line);
        screen.lines().map(|line| serde_json::from_str(line).unwrap()).collect()
    };
    let why = json("why --json");
    assert_eq!((why.len(), &why[0]["stopped"]), (1, &true.into()));
    let copies = json("undo --list --json");
    assert_eq!((copies.len(), &copies[0]["files"]), (1, &2.into()), "{copies:?}");
    // `--json` alone puts nothing back either.
    assert_eq!(json("undo --json"), copies);
    assert!(!here.join("dist").exists());
    assert_eq!(json("keys --json"), Vec::<serde_json::Value>::new());
    assert_eq!(json("keys list --json"), Vec::<serde_json::Value>::new());
    let doctor = json("doctor --json");
    assert!(doctor.len() == 1 && doctor[0]["issues"].is_array(), "{doctor:?}");
}

/// Somebody changed a file after the command: undo says that it goes too.
#[test]
fn undo_tells_of_a_change_that_goes_with_it() {
    let rv = Installed::with_project();
    let here = rv.project();
    assert!(rv.agent_runs("echo gone > a.txt"));
    std::fs::write(here.join("a.txt"), "mine\n").unwrap();
    let soon = std::time::SystemTime::now() + std::time::Duration::from_secs(60);
    let file = std::fs::File::options().write(true).open(here.join("a.txt")).unwrap();
    file.set_modified(soon).unwrap();
    let (list, _) = rv.screen(&here, "undo --list --json");
    assert!(list.contains("\"changed_since\":[\"") && list.contains("a.txt\"]"), "{list}");
    let (screen, code) = rv.screen(&here, "undo");
    assert_eq!((code, rv.read("a.txt").as_str()), (0, "one\nwork\n"), "{screen}");
    let told = "a.txt was changed after Claude's command. rv kept that too.";
    assert!(screen.contains(told), "{screen}");
    rv.screen(&here, &format!("undo {}", last_word(&screen)));
    assert_eq!(rv.read("a.txt"), "mine\n");
}

/// What a box stopped is written down when the box ends, after what ran later.
#[test]
fn the_log_goes_by_the_time_of_each_command() {
    let rv = Installed::with_project();
    let here = rv.project();
    assert!(!rv.agent_runs("git push --force origin main"));
    assert!(rv.agent_runs("rm a.txt"));
    assert!(!rv.agent_runs("git reset --hard"));
    let screens = || ["log", "log --stopped", ""].map(|line| rv.screen(&here, line).0);
    let before = screens();
    let folder = rv.home.path().join(".rv/log");
    let file = std::fs::read_dir(folder).unwrap().next().unwrap().unwrap().path();
    let text = std::fs::read_to_string(&file).unwrap();
    let (first, rest) = text.split_once('\n').unwrap();
    std::fs::write(&file, format!("{rest}{first}\n")).unwrap();
    assert_eq!(screens(), before);
}

#[test]
fn the_log_names_the_project_when_there_is_more_than_one() {
    let rv = Installed::with_project();
    let here = rv.project();
    assert!(rv.agent_runs("rm a.txt"));
    assert!(!rv.screen(&here, "log").0.contains("shop"));
    rv.sh("mkdir ../blog && git init -q ../blog");
    let blog = here.with_file_name("blog");
    rv.rv(&["hook", "claude"], &Installed::call(&blog, "git push --force origin main"));
    let (screen, _) = rv.screen(&here, "log");
    assert!(screen.contains("Claude  blog  ✕ git push"), "{screen}");
    assert!(screen.contains("Claude  shop  ↶ rm a.txt"), "{screen}");
}

#[test]
fn every_word_explains_itself() {
    let rv = Installed::with_project();
    let here = rv.project();
    let (front, code) = rv.screen(&here, "--help");
    assert_eq!(code, 0);
    assert!(front.starts_with("rv  ") && !front.contains("Usage"), "{front}");
    assert_eq!(rv.screen(&here, "help").0, front);
    for word in ["claude", "undo", "why", "keys", "mcp", "log", "test", "run", "uninstall"] {
        let (page, code) = rv.screen(&here, &format!("{word} --help"));
        assert_eq!(code, 0, "{word}: {page}");
        assert!(page.starts_with(&format!("rv {word}  ")), "{word}: {page}");
        assert!(page.contains(&format!("  rv {word}")), "{word}: {page}");
        assert!(page.lines().all(|line| line.chars().count() <= 80), "{word}: {page}");
    }
}
