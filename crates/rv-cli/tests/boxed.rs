//! `rv claude` from the first word to the receipt, with an `msb` that boots
//! nothing and an agent that is a script.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use common::terminal::Terminal;
use common::world::{World, program, sh, wait_for};

#[test]
fn work_comes_home_and_undo_takes_it_back() {
    let world = World::new();
    world.agent(
        "printf 'three\\n' >> a.txt; rm b.txt; mkdir src; echo new > src/new.txt; \
         printf '%s' \"$*\" > words.txt; echo said-by-the-agent; exit 3",
    );
    let (said, output) = world.run("claude --continue");
    println!("{said}");
    assert_eq!(output.status.code(), Some(3));
    assert_eq!(String::from_utf8_lossy(&output.stdout), "said-by-the-agent\n");
    assert_eq!(world.read("a.txt"), "one\nthree\n");
    assert_eq!(world.read("words.txt"), "--continue");
    assert!(!world.shop("b.txt").exists());
    assert!(said.contains("Changed   4 files +3 −1  a.txt · b.txt · src/new.txt · …"), "{said}");
    assert!(said.contains("> Take it all back: rv undo"), "{said}");
    assert!(world.runs().is_empty());

    let undone = world.rv(&world.shop(""), "undo").output().unwrap();
    assert!(undone.status.success(), "{undone:?}");
    assert_eq!((&*world.read("a.txt"), &*world.read("b.txt")), ("one\n", "two\n"));
    assert!(!world.shop("src").exists());

    // Only new files: there is nothing to bring back, and all to take away.
    world.agent("mkdir lib; echo x > lib/x; echo y > lib/y");
    world.run("claude");
    assert!(world.shop("lib/y").exists());
    let undone = world.rv(&world.shop(""), "undo").output().unwrap();
    let said = String::from_utf8(undone.stdout).unwrap();
    assert!(said.contains("✓ lib is gone again  2 files"), "{said}");
    assert!(!world.shop("lib").exists());
}

/// What an agent does is judged in the box as it would be outside, and the
/// receipt and `rv why` tell.
#[test]
fn a_stop_in_the_box_is_told_outside() {
    let world = World::new();
    world.agent(
        r#"call='{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git push --force origin main"}}'
        printf '%s' "$call" | "$HOME/.rv/bin/rv" hook claude"#,
    );
    let (said, output) = world.run("claude");
    assert!(String::from_utf8_lossy(&output.stdout).contains("deny"), "{output:?}");
    assert!(
        said.contains("✓ rv claude is done  ")
            && said.contains(" s  box stopped\n\n  Changed   nothing\n"),
        "{said}"
    );
    assert!(
        said.contains(
            "  Stopped   git push --force origin main\n\n> See why it was stopped: rv why"
        ),
        "{said}"
    );
    let why = world.rv(&world.shop(""), "why").output().unwrap();
    let why = String::from_utf8(why.stdout).unwrap();
    assert!(
        why.contains("rv why  STOPPED") && why.contains("git push --force origin main"),
        "{why}"
    );
}

/// Claude puts these settings above those of a project, which may leave rv out.
#[test]
fn rv_stands_above_a_project_in_a_box() {
    let world = World::new();
    world.agent("");
    world.run("claude");
    let above = std::fs::read_to_string(world.boxes("above-projects")).unwrap();
    let (at, settings) = above.split_once('\n').unwrap();
    assert_eq!(at, "/etc/claude-code/managed-settings.json");
    let settings: serde_json::Value = serde_json::from_str(settings).unwrap();
    let asks = settings["hooks"]["PreToolUse"][0]["hooks"][0]["command"].as_str().unwrap();
    assert!(asks.contains("/home/rv/.rv/bin/rv"), "{asks}");
}

/// A box can say that rv stopped any command in there, also ones whose reason
/// takes long to find.
#[test]
fn a_box_cannot_keep_rv_busy_with_stops() {
    let world = World::new();
    let fifo = world.home.path().join("fifo");
    sh(world.home.path(), "mkfifo fifo");
    world.agent(&format!(
        r#"stop='{{"id":"aaaaaa%s","at":"2026-01-01T00:00:00Z","cwd":"/work","kind":"shell","what":"claude --settings {}"}}'
        stops=$(for i in $(seq 10 49); do printf "$stop," $i; done)
        echo "{{\"ended\":{{\"stops\":[${{stops%,}}]}}}}" > note
        mv note "$HOME"/../../../copies/*/talk/note
        kill -KILL $PPID"#,
        fifo.display()
    ));
    let start = Instant::now();
    let (said, _) = world.run("claude");
    let took = start.elapsed();
    assert!(said.contains("  Stopped   claude --settings "), "{said}");
    assert!(said.contains("  and 39 more\n"), "{said}");
    // One at a time they would take a minute.
    assert!(took < Duration::from_secs(40), "{took:?}");
}

#[test]
fn the_box_sees_stand_ins_only() {
    let world = World::new();
    let secret = "sk_live_51H8abcdefGHIJKLmnop";
    let env = format!("STRIPE_SECRET_KEY={secret}\nJWT=thisisaverylongsecret\nPORT=3000\n");
    std::fs::write(world.shop(".env"), &env).unwrap();
    world.agent(
        "env > seen.txt; cat .env >> seen.txt; cat \"$HOME\"/../../../copies/*/box.json >> seen.txt; \
         echo NEW=1 >> .env",
    );
    let (said, _) = world.run("claude");
    let seen = world.read("seen.txt");
    assert!(!seen.contains(secret) && !seen.contains("thisisaverylongsecret"), "{seen}");
    assert!(seen.contains("STRIPE_SECRET_KEY=sk_") && seen.contains("PORT=3000"), "{seen}");
    assert!(seen.contains("GIT_CONFIG_VALUE_1=t"), "{seen}");
    assert!(said.contains("✓ Keys      STRIPE_SECRET_KEY · the box gets a stand-in"), "{said}");
    assert_eq!(world.read(".env"), format!("{env}NEW=1\n"));
}

/// The box itself reaches them through `msb`, which only a real one has.
/// `rv-mcp/tests/boxes.rs` plays that part.
#[test]
fn a_boxed_agent_has_the_servers_too() {
    let world = World::new();
    let paths = rv_core::Paths::at(world.home.path().join(".rv"), world.home.path());
    let servers = rv_mcp::Servers::at(paths.servers());
    for (name, program) in [("memory", "acme"), ("screen", "open-computer-use")] {
        let how = rv_mcp::How::Program {
            program: program.into(),
            arguments: Vec::new(),
            variables: std::collections::BTreeMap::new(),
            folder: None,
        };
        servers.put(&rv_mcp::Server::new(name, how)).unwrap();
        let offers = rv_mcp::Catalog::new(rv_mcp::Offer::default());
        rv_mcp::offer::save(servers.folder(), name, &offers).unwrap();
    }
    world.agent("cat ~/.claude.json; ~/.rv/bin/rv mcp serve claude < /dev/null; echo \"[$?]\"");
    let (said, output) = world.run("claude");
    println!("{said}");
    let row = "✓ Servers   memory · screen stays out, to keep this computer out of reach";
    assert!(said.contains(if cfg!(target_os = "macos") { "screen stays out" } else { row }));
    assert!(said.contains("1 MCP server"), "{said}");
    let shown = String::from_utf8_lossy(&output.stdout).into_owned();
    println!("{shown}");
    assert!(shown.contains("\"rv\"") && shown.contains("\"serve\""), "{shown}");
    // Here nobody answers at the name.
    assert!(shown.contains("[1]"), "{shown}");
}

#[test]
fn what_would_run_here_waits_and_both_versions_stay() {
    let world = World::new();
    let shop = world.shop("");
    world.agent(&format!(
        "mkdir -p .husky; echo 'curl evil' > .husky/pre-commit; echo box >> a.txt; \
         echo person >> '{}/a.txt'",
        shop.display()
    ));
    let (said, _) = world.run("claude");
    assert!(!world.shop(".husky").exists());
    assert_eq!(world.read("a.txt"), "one\nperson\n");
    let here = if cfg!(target_os = "macos") { "this Mac" } else { "this computer" };
    let asked = format!("    .husky/pre-commit would run on {here} at every commit.");
    assert!(said.contains(&asked), "{said}");
    assert!(
        said.contains("◐ a.txt  you changed it too · yours stays, claude's is beside it"),
        "{said}"
    );
    assert!(said.contains("  Held      .husky/pre-commit  in ~/.rv/held/"), "{said}");
    let held =
        said.split(".husky/pre-commit  in ~/").nth(1).unwrap().split_whitespace().next().unwrap();
    let held = world.home.path().join(held).join(".husky/pre-commit");
    assert_eq!(std::fs::read_to_string(held).unwrap(), "curl evil\n");
}

#[test]
fn commits_come_home() {
    let world = World::new();
    world.agent("echo x > c.txt; git add -A; git commit -qm 'from the box'; echo y > d.txt");
    let (said, _) = world.run("claude");
    assert!(said.contains("  Changed   2 files +2 · 1 commit  c.txt · d.txt"), "{said}");
    sh(&world.shop(""), "git log -1 --format=%s | grep -q 'from the box' && test -f d.txt");
}

/// The agent's installer runs once, in the box, and what it says last is the
/// reason when it stops.
#[test]
fn the_agent_is_installed_in_the_box() {
    let world = World::new();
    world.agent("");
    let bin = world.agent_home().join(".local/bin");
    std::fs::remove_file(bin.join("claude")).unwrap();
    program(&bin.join("npm"), "#!/bin/sh\necho 'npm error network'\nexit 1\n");
    let (said, output) = world.run("claude");
    assert_eq!(output.status.code(), Some(1));
    assert!(said.contains("✕ Claude    its installer stopped: npm error network"), "{said}");
    assert!(world.runs().is_empty());
    program(
        &bin.join("npm"),
        "#!/bin/sh\nprintf '#!/bin/sh\\necho \"$0\" > where.txt\\n' > \"$HOME/.local/bin/claude\"\n\
         chmod +x \"$HOME/.local/bin/claude\"\necho \"$*\" >> \"$HOME/npm.txt\"\nsleep 0.5\n",
    );
    for mut rv in [world.start(), world.start()] {
        assert!(rv.wait().unwrap().success());
    }
    assert!(world.read("where.txt").trim().ends_with("/.local/bin/claude"));
    let npm = std::fs::read_to_string(world.agent_home().join("npm.txt")).unwrap();
    assert_eq!(npm, "install --global --no-fund --no-audit @anthropic-ai/claude-code\n");
    // A brief start says it too, or it would seem to hang.
    std::fs::remove_file(bin.join("claude")).unwrap();
    let rv = world.rv(&world.shop(""), "");
    let mut script = Command::new("script");
    script.current_dir(world.shop("")).env("TERM", "xterm");
    script.envs(rv.get_envs().filter_map(|(name, value)| Some((name, value?))));
    let terminal =
        Terminal::open(script, &format!("{} claude", rv.get_program().to_str().unwrap()));
    terminal.wait_for("Starting the box");
    terminal.wait_for("Installing Claude, once for every box");
    let (shown, code) = terminal.end();
    assert_eq!(code, 0, "{shown}");
    assert!(!shown.contains("Waiting for Claude to draw"), "{shown}");
}

/// OpenCode runs some models through Claude Code. Its box gets that program
/// and asks for the sign-in when the person's own model is one of them.
#[test]
fn opencode_gets_the_claude_that_a_model_needs() {
    let world = World::new();
    let paths = rv_core::Paths::at(world.home.path().join(".rv"), world.home.path());
    let home = rv_box::homes::home(&paths, rv_core::Host::Opencode, &world.shop("")).unwrap().home;
    let bin = home.join(".local/bin");
    program(
        &bin.join("opencode"),
        "#!/bin/sh\necho \"$*\" >> \"$HOME/opencode.txt\"\n[ \"$1\" = auth ] || echo opencode-draws\n",
    );
    // Its installer is not there the first time.
    program(&bin.join("npm"), "#!/bin/sh\necho 'npm error network'\nexit 1\n");
    let settings = world.home.path().join(".config/opencode/opencode.json");
    std::fs::create_dir_all(settings.parent().unwrap()).unwrap();
    std::fs::write(settings, r#"{"model": "claude-agent/opus"}"#).unwrap();
    let ran = || std::fs::read_to_string(home.join("opencode.txt")).unwrap();
    let (said, output) = world.run("opencode");
    let shown = String::from_utf8_lossy(&output.stdout).into_owned();
    assert!(output.status.success(), "{said}");
    let missing = "Claude could not be installed, and claude-agent/opus needs it.";
    assert!(shown.contains(missing) && shown.contains("opencode-draws"), "{shown}");
    assert!(!said.contains("signed in"), "{said}");

    let claude = "#!/bin/sh\n\
        file=\"$HOME/.claude/.credentials.json\"\n\
        case \"$*\" in\n\
        --version) echo '2.1.358 (Claude Code)' ;;\n\
        'auth status') test -f \"$file\" ;;\n\
        'auth login') printf 'Paste code here > '; read -r code; [ -z \"$code\" ] || echo signed-in > \"$file\" ;;\n\
        esac\n";
    std::fs::write(bin.join("claude.txt"), claude).unwrap();
    program(
        &bin.join("npm"),
        "#!/bin/sh\necho \"$*\" >> \"$HOME/npm.txt\"\ncd \"$HOME/.local/bin\"\n\
         cp claude.txt claude; chmod +x claude\n",
    );
    // A program that starts it has nobody who could sign in.
    world.run("opencode run hello");
    assert_eq!(ran(), "--auto\nrun --auto hello\n");
    let npm = std::fs::read_to_string(home.join("npm.txt")).unwrap();
    assert_eq!(npm, "install --global --no-fund --no-audit @anthropic-ai/claude-code\n");

    let open = |words: &str| {
        let rv = world.rv(&world.shop(""), "");
        let mut script = Command::new("script");
        script.current_dir(world.shop(""));
        script.envs(rv.get_envs().filter_map(|(name, value)| Some((name, value?))));
        Terminal::open(script, &format!("{} {words}", rv.get_program().to_str().unwrap()))
    };
    // A chore needs no model.
    let (shown, _) = open("opencode models").end();
    assert!(!shown.contains("Paste code"), "{shown}");
    // Without a sign-in it starts too, and the next start asks again.
    for (code, told) in [("", 0), ("a-code", 1), ("never asked", 1)] {
        let mut terminal = open("opencode");
        if code != "never asked" {
            terminal.answer("Paste code here >", code);
        }
        let (shown, _) = terminal.end();
        let asked = "Sign in to Claude once";
        assert_eq!(shown.contains(asked), code != "never asked", "{shown}");
        assert!(shown.contains("opencode-draws"), "{shown}");
        let tells = "auth login claude-agent --method claude-login";
        assert_eq!(ran().lines().filter(|line| *line == tells).count(), told, "{}", ran());
    }
}

/// Two computers can't share its database, nor the address of its program in
/// the background. The second box begins with a copy, and nothing goes on in it.
#[test]
fn two_boxes_of_opencode_keep_apart() {
    let world = World::new();
    let paths = rv_core::Paths::at(world.home.path().join(".rv"), world.home.path());
    let home = rv_box::homes::home(&paths, rv_core::Host::Opencode, &world.shop("")).unwrap().home;
    // Its database, with a chat at work. The first box keeps it open, so what
    // it wrote last is not in the main file yet.
    program(
        &home.join(".local/bin/opencode"),
        r#"#!/usr/bin/python3
import os, sqlite3, sys, time
home = os.environ["HOME"]
path = os.environ.get("OPENCODE_DB", home + "/.local/share/opencode/opencode.db")
os.makedirs(os.path.dirname(path), exist_ok=True)
base = sqlite3.connect(path, isolation_level=None)
base.execute("PRAGMA journal_mode = WAL")
base.execute("CREATE TABLE IF NOT EXISTS session_v2 (id, time_suspended, resume_attempts, doorbell)")
base.execute("CREATE TABLE IF NOT EXISTS automation (id)")
seen = base.execute("SELECT * FROM session_v2").fetchall()
alarms = base.execute("SELECT * FROM automation").fetchall()
base.execute("INSERT INTO session_v2 VALUES (?, 5, 1, 1)", (sys.argv[-1],))
base.execute("INSERT INTO automation VALUES (1)")
with open(home + "/" + sys.argv[-1] + ".txt", "w") as file:
    print(os.path.basename(path), os.environ.get("XDG_STATE_HOME", "-").split("/")[-1], file=file)
    print(seen, len(alarms), file=file)
while sys.argv[-1] == "first" and not os.path.exists(home + "/second.txt"):
    time.sleep(0.02)
"#,
    );
    let said = |name: &str| std::fs::read_to_string(home.join(format!("{name}.txt")));
    let open = |name: &str| world.rv(&world.shop(""), &format!("opencode run {name}"));
    let mut first = open("first").stderr(Stdio::null()).stdout(Stdio::null()).spawn().unwrap();
    let start = Instant::now();
    while said("first").map_or(true, |said| said.lines().count() < 2) {
        assert!(start.elapsed() < Duration::from_secs(30), "the first box does not start");
        std::thread::sleep(Duration::from_millis(20));
    }
    assert!(open("second").output().unwrap().status.success());
    assert!(first.wait().unwrap().success());
    assert_eq!(said("first").unwrap(), "opencode.db -\n[] 0\n");
    let quiet = "('first', None, 0, 0)";
    assert_eq!(said("second").unwrap(), format!("opencode-2.db opencode-2\n[{quiet}] 0\n"));
    // One after the other needs no second one, and what a box left at work
    // does not go on in the next.
    assert!(open("third").output().unwrap().status.success());
    assert_eq!(said("third").unwrap(), format!("opencode.db -\n[{quiet}] 1\n"));
}

#[test]
fn two_boxes_of_codex_keep_apart() {
    let world = World::new();
    let paths = rv_core::Paths::at(world.home.path().join(".rv"), world.home.path());
    let home = rv_box::homes::home(&paths, rv_core::Host::Codex, &world.shop("")).unwrap().home;
    program(
        &home.join(".local/bin/codex"),
        r#"#!/bin/sh
for name; do :; done
echo "${CODEX_SQLITE_HOME##*/} $1 $2" > "$HOME/$name.half"
mv "$HOME/$name.half" "$HOME/$name.txt"
[ "$name" != first ] || until [ -e "$HOME/second.txt" ]; do sleep 0.02; done
"#,
    );
    let said = |name: &str| std::fs::read_to_string(home.join(format!("{name}.txt")));
    let open = |name: &str| world.rv(&world.shop(""), &format!("codex exec {name}"));
    let mut first = open("first").stderr(Stdio::null()).stdout(Stdio::null()).spawn().unwrap();
    wait_for("the first box", || said("first").is_ok());
    assert!(open("second").output().unwrap().status.success());
    assert!(first.wait().unwrap().success());
    // No box starts Codex's program in the background: they share its address.
    let quiet = "-c features.daemon_auto_start=false";
    assert_eq!(said("first").unwrap(), format!(" {quiet}\n"));
    assert_eq!(said("second").unwrap(), format!("seat-2 {quiet}\n"));
}

#[test]
fn a_start_that_fails_leaves_nothing() {
    let world = World::first();
    std::fs::write(world.boxes("no-connection"), "").unwrap();
    world.agent("");
    let (said, output) = world.run("claude");
    assert_eq!(output.status.code(), Some(1));
    assert!(said.contains("✕ Image     stopped at 3 of 1,214 MB · no connection"), "{said}");
    assert!(said.contains("What arrived is kept."), "{said}");
    assert!(said.contains("> Back online? Pick it up: rv claude"), "{said}");
    std::fs::remove_file(world.boxes("no-connection")).unwrap();
    std::fs::write(world.boxes("does-not-boot"), "").unwrap();
    let (said, output) = world.run("claude");
    assert_eq!(output.status.code(), Some(1));
    assert!(said.contains("✕ Box       the box did not start"), "{said}");
    assert!(world.runs().is_empty());

    // The home folder is no project.
    let home = world.home.path().canonicalize().unwrap();
    let output = world.rv(&home, "claude").output().unwrap();
    assert_eq!(output.status.code(), Some(64));
    assert!(String::from_utf8_lossy(&output.stderr).contains("Go to a project first."));
}

#[test]
fn two_starts_in_one_folder() {
    let world = World::first();
    std::fs::write(world.boxes("pull-takes"), "1").unwrap();
    // Each waits until the other one works too.
    world.agent(
        "touch \"$HOME/here-$$\"; for try in $(seq 200); do \
         [ $(ls \"$HOME\" | grep -c here-) -ge 2 ] && break; sleep 0.05; done; \
         echo $$ > \"from-$$.txt\"; echo $$ >> a.txt",
    );
    let outputs = [world.start(), world.start()].map(|rv| rv.wait_with_output().unwrap());
    assert!(outputs.iter().all(|output| output.status.success()), "{outputs:#?}");
    let said = outputs.map(|output| String::from_utf8(output.stderr).unwrap());
    let names = std::fs::read_dir(world.shop("")).unwrap();
    let names: Vec<_> = names.map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
    assert_eq!(names.iter().filter(|name| name.starts_with("from-")).count(), 2, "{names:?}");
    // One came home first; to the other it is the person's version.
    assert_eq!(names.iter().filter(|name| name.starts_with("a.txt")).count(), 2, "{names:?}");
    assert_eq!(said.iter().filter(|said| said.contains("yours stays")).count(), 1, "{said:?}");
    let asked = std::fs::read_to_string(world.boxes("asked")).unwrap();
    assert_eq!(asked.lines().filter(|line| line.starts_with("pull")).count(), 1, "{asked}");
}

fn signal(name: &str, child: &Child) {
    let id = child.id().to_string();
    assert!(Command::new("kill").args([name, &id]).status().unwrap().success());
}

#[test]
fn ctrl_c_during_the_download_keeps_it() {
    let world = World::first();
    world.agent("echo ran > ran.txt");
    std::fs::write(world.boxes("pull-takes"), "30").unwrap();
    let rv = world.start();
    wait_for("the download", || world.boxes("cache/layer").exists());
    std::thread::sleep(Duration::from_millis(300));
    signal("-INT", &rv);
    let output = rv.wait_with_output().unwrap();
    let said = String::from_utf8(output.stderr).unwrap();
    assert_eq!(output.status.code(), Some(130), "{said}");
    assert!(said.contains("✕ Stopped   nothing started · 3 of 1,214 MB kept"), "{said}");
    assert!(said.contains("> Pick it up: rv claude"), "{said}");
    assert!(world.runs().is_empty() && !world.shop("ran.txt").exists());
}

/// The window closes, or rv is killed: a second rv ends the box, brings the
/// work home, and bare `rv` tells it once.
#[test]
fn work_comes_home_when_rv_is_killed() {
    for how in ["-KILL", "-HUP", "-TERM"] {
        let world = World::new();
        world.agent("echo half > done.txt; echo x > .envrc; touch \"$HOME/works\"; sleep 60");
        let mut rv = world.start();
        wait_for("the agent", || world.agent_home().join("works").exists());
        signal(how, &rv);
        rv.wait().unwrap();
        wait_for("the end of the box", || world.runs().is_empty());
        assert_eq!(world.read("done.txt"), "half\n");
        let asked = std::fs::read_to_string(world.boxes("asked")).unwrap();
        // It ends by itself first: a box that is cut off may still hold
        // something that its agent wrote.
        let mut last = asked.lines().rev();
        assert!(last.next().unwrap().starts_with("rm --force rv-"), "{asked}");
        assert!(last.next().unwrap().starts_with("stop --quiet --timeout 5 rv-"), "{asked}");

        wait_for("word of it", || world.boxes("away").read_dir().is_ok_and(|d| d.count() > 0));
        // A program that types `rv` does not use the message up.
        let output = world.rv(&world.shop(""), "").output().unwrap();
        assert!(!String::from_utf8(output.stdout).unwrap().contains("While you were away"));
        assert_eq!(world.boxes("away").read_dir().unwrap().count(), 1);
        let screen = || {
            let rv = world.rv(&world.shop(""), "");
            let mut script = Command::new("script");
            script.current_dir(world.shop(""));
            script.envs(rv.get_envs().filter_map(|(name, value)| Some((name, value?))));
            let line = rv.get_program().to_str().unwrap().to_owned();
            Terminal::open(script, &line).end().0
        };
        let said = screen();
        if !said.contains("While you were away") {
            // An agent runs this test, and it is not for that one either.
            assert_eq!(world.boxes("away").read_dir().unwrap().count(), 1, "{said}");
            continue;
        }
        assert!(said.contains("✓ Claude in ~/shop ended when its window closed"), "{said}");
        assert!(said.contains("Brought home 1 file. rv undo there takes it back."), "{said}");
        assert!(said.contains("Held .envrc in ~/.rv/held/"), "{said}");
        assert!(!screen().contains("While you were away"));
    }
}

/// The computer goes off: neither rv is left. The next start finds the work.
#[test]
fn the_next_start_brings_home_what_a_crash_left() {
    let world = World::new();
    world.agent("echo half > done.txt; touch \"$HOME/works\"; exec sleep 61.73");
    let mut rv = world.start();
    wait_for("the agent", || world.agent_home().join("works").exists());
    let bin = world.home.path().join(".rv").display().to_string();
    for all in [&*bin, "sleep 61.73"] {
        assert!(Command::new("pkill").args(["-KILL", "-f", all]).status().unwrap().success());
    }
    rv.wait().unwrap();
    std::thread::sleep(Duration::from_millis(300));
    assert_eq!(world.runs().len(), 1);
    assert!(!world.shop("done.txt").exists());
    assert!(world.run("uninstall").0.contains("its work has not come home yet"));

    world.agent("test -f done.txt && echo seen > seen.txt");
    let (said, _) = world.run("claude");
    assert!(said.contains("✓ Tidied    1 file of Claude's came home to ~/shop"), "{said}");
    assert_eq!((&*world.read("done.txt"), &*world.read("seen.txt")), ("half\n", "seen\n"));
    assert!(world.runs().is_empty());
}

/// Killed at any moment, nothing that the agent finished is lost, and
/// nothing stays behind.
#[test]
fn killed_at_each_step() {
    let world = World::new();
    for step in 0..24 {
        let name = format!("work-{step}.txt");
        world.agent(&format!(
            "for i in 1 2 3 4 5; do echo $i > {step}-$i.txt; done; echo all > {name}; \
             touch \"$HOME/did-{step}\""
        ));
        let mut rv = world.start();
        std::thread::sleep(Duration::from_millis(step * 25));
        let _ = Command::new("kill").args(["-KILL", &rv.id().to_string()]).status();
        rv.wait().unwrap();
        world.agent("");
        let (said, output) = world.run("claude");
        assert!(output.status.success(), "{step}: {said}");
        let start = Instant::now();
        while !world.runs().is_empty() {
            assert!(
                start.elapsed() < Duration::from_secs(20),
                "{step}: {:?}\n{said}",
                world.runs()
            );
            std::thread::sleep(Duration::from_millis(20));
        }
        if world.boxes(&format!("home/claude/did-{step}")).exists() {
            assert_eq!(world.read(&name), "all\n", "{step}: {said}");
            assert_eq!(world.read(&format!("{step}-5.txt")), "5\n", "{step}: {said}");
        }
        let names = std::fs::read_dir(world.shop("")).unwrap();
        let mut names = names.map(|entry| entry.unwrap().file_name().into_string().unwrap());
        assert!(!names.any(|name| name.starts_with(".rv-")), "{step}");
    }
}

/// What `rv claude` shows in a terminal this wide, and its status. Afterwards
/// the terminal is as it was.
/// One folder that belongs to somebody else keeps nobody from working in the
/// others.
#[test]
fn a_box_starts_without_what_rv_cannot_read() {
    if rustix::process::geteuid().is_root() {
        // Root reads every folder, and so none is missing.
        return work_comes_home_and_undo_takes_it_back();
    }
    let world = World::new();
    sh(&world.shop(""), "mkdir -p data/db/deep && echo x > data/db/x && chmod 000 data/db");
    world
        .agent("printf 'three\\n' >> a.txt; ls data > seen.txt; mkdir data/db; echo y > data/db/x");
    let (said, output) = world.run("claude");
    let (shown, _) = in_a_terminal(&world, 90);
    let status = world.shop("data/db").metadata().unwrap().permissions();
    sh(&world.shop(""), "chmod 755 data/db");
    assert!(output.status.success(), "{said}");
    assert!(said.contains("Folder    rv can't read data/db. The box starts without it."), "{said}");
    assert!(said.contains("rv can't open the folder it belongs in"), "{said}");
    assert!(world.read("a.txt").starts_with("one\nthree\n"));
    assert_eq!((&*world.read("seen.txt"), &*world.read("data/db/x")), ("", "x\n"));
    assert_eq!(std::os::unix::fs::PermissionsExt::mode(&status) & 0o777, 0);
    // It stays above the agent, where the finished rows were.
    assert!(shown.contains("The box starts without it."), "{shown}");
}

/// An agent would look for the file, and its person would not know why.
#[test]
fn a_file_that_stays_out_for_its_keys_is_named_below_ready() {
    let world = World::new();
    world.agent("ls > seen.txt");
    let (said, _) = world.run("claude");
    assert!(!said.contains("stays out"), "{said}");
    let shown = |columns| {
        let (said, status) = in_a_terminal(&world, columns);
        assert_eq!(status, Some(0), "{said}");
        let words = console::strip_ansi_codes(&said).replace('\r', "");
        words.split_once("✓ Ready").unwrap().1.to_owned()
    };
    sh(&world.shop(""), "printf '\\060\\202\\001\\000' > app.p12");
    let below = shown(90);
    assert!(below.contains("\n ◐ Folder    app.p12 stays out, for its keys\n"), "{below}");
    assert!(!world.read("seen.txt").contains("app.p12"));
    sh(&world.shop(""), "cp app.p12 more.p12; cp app.p12 other.p12");
    let below = shown(90);
    assert!(below.contains("app.p12 and 2 more stay out, for their keys\n"), "{below}");
    let below = shown(40);
    assert!(below.contains("for their") && !below.contains('…'), "{below}");
    let (said, _) = world.run("claude");
    assert_eq!(said.matches("app.p12").count(), 1, "{said}");
}

/// The path is there to its end, and nobody is sent to `rv doctor`, which
/// cannot help.
#[test]
fn a_repository_that_rv_cannot_read_is_named_to_its_end() {
    if rustix::process::geteuid().is_root() {
        return why_nothing_started_is_said_to_the_end();
    }
    let world = World::new();
    let deep = ".git/refs/heads/a-long-name-of-somebody/and-one-more-of-them/the-end";
    sh(&world.shop(""), &format!("mkdir -p {deep} && chmod 000 {deep}"));
    let (said, status) = in_a_terminal(&world, 50);
    sh(&world.shop(""), &format!("chmod 755 {deep}"));
    let said = console::strip_ansi_codes(&said).replace('\r', "");
    assert_eq!(status, Some(1), "{said}");
    let on = "\n             ";
    assert!(said.contains(&format!("~/shop/.git/refs/heads/{on}")), "{said}");
    assert!(said.contains("/the-end\n") && !said.contains('…'), "{said}");
    assert!(said.contains("Nothing in shop changed.\n") && !said.contains("doctor"), "{said}");
    assert!(said.contains("Try again: rv claude"), "{said}");
}

fn in_a_terminal(world: &World, columns: u16) -> (String, Option<i32>) {
    use rustix::pty::{OpenptFlags, grantpt, openpt, ptsname, unlockpt};
    use rustix::termios::{LocalModes, Winsize, tcgetattr, tcsetwinsize};

    let ours = openpt(OpenptFlags::RDWR | OpenptFlags::NOCTTY).unwrap();
    grantpt(&ours).unwrap();
    unlockpt(&ours).unwrap();
    let path = ptsname(&ours, Vec::new()).unwrap().into_string().unwrap();
    let theirs = std::fs::File::options().read(true).write(true).open(path).unwrap();
    let size = Winsize { ws_row: 30, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0 };
    tcsetwinsize(&theirs, size).unwrap();
    let modes = |at: &std::fs::File| {
        let mut modes = tcgetattr(at).unwrap();
        // A Mac's own note that something typed waits to be read again.
        modes.local_modes.remove(LocalModes::PENDIN);
        format!("{modes:?}")
    };
    let before = modes(&theirs);

    let reader = std::thread::spawn(move || {
        let (mut ours, mut all) = (std::fs::File::from(ours), Vec::new());
        // Ends with an error when nobody has the other side any more.
        let _ = std::io::Read::read_to_end(&mut ours, &mut all);
        String::from_utf8_lossy(&all).into_owned()
    });
    let mut rv = world.rv(&world.shop(""), "claude");
    let side = || Stdio::from(theirs.try_clone().unwrap());
    let status = rv.stdin(side()).stdout(side()).stderr(side()).env_remove("NO_COLOR");
    let status = status.env("TERM", "xterm-256color").status().unwrap();
    drop(rv);
    assert_eq!(modes(&theirs), before);
    drop(theirs);
    (reader.join().unwrap(), status.code())
}

/// An agent leaves the terminal in any state, or is killed. Afterwards it is
/// as it was, and the steps are one line.
#[test]
fn the_terminal_is_as_it_was() {
    let world = World::new();
    world.agent(
        "stty raw -echo -isig; printf '\\033[?1049h\\033[?1000h\\033[?2004h\\033[31mdrawn'; \
         echo x > x.txt; kill -9 $$",
    );
    let (said, status) = in_a_terminal(&world, 90);
    assert_eq!(status, Some(137));
    let after = said.split("drawn").nth(1).unwrap();
    for off in ["\u{1b}[?1000l", "\u{1b}[?2004l", "\u{1b}[?1047l", "\u{1b}[?25h", "\u{1b}[0m"] {
        assert!(after.contains(off), "{off:?}: {after:?}");
    }
    let before = said.split("drawn").next().unwrap();
    // The steps take turns in one line, which becomes the one that stays.
    let words = console::strip_ansi_codes(before);
    assert!(words.contains("Copying shop") && words.contains("✓ Ready"), "{words:?}");
    assert!(!words.contains("✓ Folder"), "{words:?}");
    assert!(after.contains("1 file") && after.contains("x.txt"), "{after:?}");
}

#[test]
fn why_nothing_started_is_said_to_the_end() {
    let world = World::new();
    std::fs::remove_file(world.home.path().join(".rv/lib/rv-linux")).unwrap();
    let (said, status) = in_a_terminal(&world, 50);
    assert_eq!(status, Some(1));
    let said = console::strip_ansi_codes(&said).replace('\r', "");
    // Behind the margin, as far in as the text after the label.
    let why = "missing.\n             Install rv again; it comes with it.\n";
    assert!(said.contains(why), "{said}");
}
