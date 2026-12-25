//! `rv claude` from the first word to the receipt, with an `msb` that boots
//! nothing and an agent that is a script.

#![allow(missing_docs, clippy::unwrap_used, clippy::panic, clippy::indexing_slicing)]

mod common;

use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};
use std::time::{Duration, Instant};

struct World {
    home: tempfile::TempDir,
}

fn sh(folder: &Path, line: &str) {
    let mut shell = Command::new("sh");
    shell.args(["-c", line]).current_dir(folder).env("GIT_CONFIG_GLOBAL", "/dev/null");
    let output = shell.output().unwrap();
    assert!(output.status.success(), "{line}: {output:?}");
}

fn program(path: &Path, text: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
    std::fs::set_permissions(path, PermissionsExt::from_mode(0o755)).unwrap();
}

impl World {
    /// A computer on which a box started before, with a project in `shop`.
    fn new() -> Self {
        let world = Self::first();
        std::fs::write(world.boxes("image"), rv_box::IMAGE).unwrap();
        world
    }

    fn first() -> Self {
        // A short path: sockets have to fit below it.
        let home = tempfile::tempdir_in("/tmp").unwrap();
        let root = home.path().join(".rv2");
        std::fs::create_dir_all(root.join("bin")).unwrap();
        std::fs::create_dir_all(root.join("box")).unwrap();
        // By another program: a file that this one has open for writing
        // cannot be started.
        std::fs::create_dir_all(root.join("lib")).unwrap();
        for to in ["bin/rv", "lib/rv-linux"] {
            let rv = env!("CARGO_BIN_EXE_rv");
            assert!(Command::new("cp").arg(rv).arg(root.join(to)).status().unwrap().success());
        }
        let msb = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/common/msb.sh");
        assert!(Command::new("cp").arg(msb).arg(root.join("lib/msb")).status().unwrap().success());
        std::fs::set_permissions(root.join("lib/msb"), PermissionsExt::from_mode(0o755)).unwrap();
        let world = Self { home };
        let shop = world.shop("");
        std::fs::create_dir(&shop).unwrap();
        sh(
            &shop,
            "git init -q -b main && git config user.name t && git config user.email t@example.com \
             && printf 'one\\n' > a.txt && printf 'two\\n' > b.txt && git add -A && git commit -qm 1",
        );
        world
    }

    fn shop(&self, name: &str) -> PathBuf {
        self.home.path().canonicalize().unwrap().join("shop").join(name)
    }

    fn boxes(&self, name: &str) -> PathBuf {
        self.home.path().join(".rv2/box").join(name)
    }

    /// What the agent does in the box: lines for a shell.
    fn agent(&self, script: &str) {
        let paths = rv_core::Paths::at(self.home.path().join(".rv2"), self.home.path());
        let home = rv_box::run::home(&paths, rv_core::Host::Claude).unwrap();
        program(&home.join(".local/bin/claude"), &format!("#!/bin/bash\n{script}\n"));
    }

    fn rv(&self, folder: &Path, line: &str) -> Command {
        let mut rv = Command::new(self.home.path().join(".rv2/bin/rv"));
        rv.args(line.split_whitespace()).current_dir(folder);
        rv.env("RV_TEST_MSB", "1").env("GIT_CONFIG_GLOBAL", "/dev/null");
        rv.stdin(Stdio::null()).stdout(Stdio::piped()).stderr(Stdio::piped());
        rv
    }

    fn run(&self, line: &str) -> (String, Output) {
        let output = self.rv(&self.shop(""), line).output().unwrap();
        (String::from_utf8(output.stderr.clone()).unwrap(), output)
    }

    fn start(&self) -> Child {
        self.rv(&self.shop(""), "claude").spawn().unwrap()
    }

    fn runs(&self) -> Vec<PathBuf> {
        let folders = std::fs::read_dir(self.boxes("copies")).into_iter().flatten();
        folders.map(|entry| entry.unwrap().path()).collect()
    }

    fn read(&self, name: &str) -> String {
        std::fs::read_to_string(self.shop(name)).unwrap_or_default()
    }
}

fn wait_for(what: &str, is_there: impl Fn() -> bool) {
    let start = Instant::now();
    while !is_there() {
        assert!(start.elapsed() < Duration::from_secs(20), "{what} did not happen");
        std::thread::sleep(Duration::from_millis(20));
    }
}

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
    assert!(said.contains("> Take it all back: rv2 undo"), "{said}");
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
    assert!(said.contains("2 files that were not there are gone again"), "{said}");
    assert!(!world.shop("lib").exists());
}

/// What an agent does is judged in the box as it would be outside, and the
/// receipt and `rv why` tell.
#[test]
fn a_stop_in_the_box_is_told_outside() {
    let world = World::new();
    world.agent(
        r#"call='{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"git push --force origin main"}}'
        printf '%s' "$call" | "$HOME/.rv2/bin/rv" hook claude"#,
    );
    let (said, output) = world.run("claude");
    assert!(String::from_utf8_lossy(&output.stdout).contains("deny"), "{output:?}");
    assert!(
        said.contains("✓ rv claude is done  1 s  box stopped\n\n  Changed   nothing\n"),
        "{said}"
    );
    assert!(
        said.contains(
            "  Stopped   git push --force origin main\n\n> See why it was stopped: rv2 why"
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

/// A box can say that rv stopped any command in there, also ones whose reason
/// takes long to find.
#[test]
fn a_box_cannot_keep_rv_busy_with_stops() {
    let world = World::new();
    let fifo = world.home.path().join("fifo");
    sh(world.home.path(), "mkfifo fifo");
    world.agent(&format!(
        r#"stop='{{"id":"aaaaaa%s","at":"2026-01-01T00:00:00Z","cwd":"/work","kind":"shell","what":"claude --settings {}"}}'
        stops=$(for i in 10 11 12 13 14 15 16 17 18 19; do printf "$stop," $i; done)
        echo "{{\"ended\":{{\"stops\":[${{stops%,}}]}}}}" > note
        mv note "$HOME"/../../copies/*/talk/note
        kill -KILL $PPID"#,
        fifo.display()
    ));
    let start = Instant::now();
    let (said, _) = world.run("claude");
    let took = start.elapsed();
    assert!(said.contains("  Stopped   claude --settings "), "{said}");
    assert!(said.contains("  and 9 more\n"), "{said}");
    assert!(took < Duration::from_secs(6), "{took:?}");
}

#[test]
fn the_box_sees_stand_ins_only() {
    let world = World::new();
    let secret = "sk_live_51H8abcdefGHIJKLmnop";
    let env = format!("STRIPE_SECRET_KEY={secret}\nJWT=thisisaverylongsecret\nPORT=3000\n");
    std::fs::write(world.shop(".env"), &env).unwrap();
    world.agent(
        "env > seen.txt; cat .env >> seen.txt; cat \"$HOME\"/../../copies/*/box.json >> seen.txt; \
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
    let paths = rv_core::Paths::at(world.home.path().join(".rv2"), world.home.path());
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
    world.agent("cat ~/.claude.json; ~/.rv2/bin/rv mcp serve claude < /dev/null; echo \"[$?]\"");
    let (said, output) = world.run("claude");
    println!("{said}");
    let row = "✓ Servers   memory · screen stays out, to keep this computer out of reach";
    assert!(said.contains(if cfg!(target_os = "macos") { "screen stays out" } else { row }));
    assert!(said.contains("1 MCP server"), "{said}");
    let shown = String::from_utf8_lossy(&output.stdout).into_owned();
    println!("{shown}");
    assert!(shown.contains("\"rv2\"") && shown.contains("\"serve\""), "{shown}");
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
    assert!(
        said.contains("    .husky/pre-commit would run on this computer at every commit."),
        "{said}"
    );
    assert!(
        said.contains("◐ a.txt  you changed it too · yours stays, claude's is beside it"),
        "{said}"
    );
    assert!(said.contains("  Held      .husky/pre-commit  in ~/.rv2/held/"), "{said}");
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
    let bin = world.boxes("home/claude/.local/bin");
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
    let npm = std::fs::read_to_string(world.boxes("home/claude/npm.txt")).unwrap();
    assert_eq!(npm, "install --global --no-fund --no-audit @anthropic-ai/claude-code\n");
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
    assert!(said.contains("> Back online? Pick it up: rv2 claude"), "{said}");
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
    assert!(said.contains("> Pick it up: rv2 claude"), "{said}");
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
        wait_for("the agent", || world.boxes("home/claude/works").exists());
        signal(how, &rv);
        rv.wait().unwrap();
        wait_for("the end of the box", || world.runs().is_empty());
        assert_eq!(world.read("done.txt"), "half\n");
        let asked = std::fs::read_to_string(world.boxes("asked")).unwrap();
        assert!(asked.lines().last().unwrap().starts_with("rm --force rv-"), "{asked}");

        wait_for("word of it", || world.boxes("away").read_dir().is_ok_and(|d| d.count() > 0));
        let screen = || {
            let output = world.rv(&world.shop(""), "").output().unwrap();
            String::from_utf8(output.stdout).unwrap()
        };
        let said = screen();
        assert!(said.contains("While you were away"), "{said}");
        assert!(said.contains("✓ claude in ~/shop ended when its window closed"), "{said}");
        assert!(said.contains("Brought home 1 file. rv2 undo there takes it back."), "{said}");
        assert!(said.contains("Held .envrc in ~/.rv2/held/"), "{said}");
        assert!(!screen().contains("While you were away"));
    }
}

/// The computer goes off: neither rv is left. The next start finds the work.
#[test]
fn the_next_start_brings_home_what_a_crash_left() {
    let world = World::new();
    world.agent("echo half > done.txt; touch \"$HOME/works\"; exec sleep 61.73");
    let mut rv = world.start();
    wait_for("the agent", || world.boxes("home/claude/works").exists());
    let bin = world.home.path().join(".rv2").display().to_string();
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

/// An agent leaves the terminal in any state, or is killed. Afterwards it is
/// as it was, and the steps are one line each.
#[test]
fn the_terminal_is_as_it_was() {
    use rustix::pty::{OpenptFlags, grantpt, openpt, ptsname, unlockpt};
    use rustix::termios::{Winsize, tcgetattr, tcsetwinsize};

    let world = World::new();
    world.agent(
        "stty raw -echo -isig; printf '\\033[?1049h\\033[?1000h\\033[?2004h\\033[31mdrawn'; \
         echo x > x.txt; kill -9 $$",
    );
    let ours = openpt(OpenptFlags::RDWR | OpenptFlags::NOCTTY).unwrap();
    grantpt(&ours).unwrap();
    unlockpt(&ours).unwrap();
    let path = ptsname(&ours, Vec::new()).unwrap().into_string().unwrap();
    let theirs = std::fs::File::options().read(true).write(true).open(path).unwrap();
    let size = Winsize { ws_row: 30, ws_col: 90, ws_xpixel: 0, ws_ypixel: 0 };
    tcsetwinsize(&theirs, size).unwrap();
    let modes = |at: &std::fs::File| format!("{:?}", tcgetattr(at).unwrap());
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
    assert_eq!(status.code(), Some(137));
    assert_eq!(modes(&theirs), before);
    drop(theirs);
    let said = reader.join().unwrap();
    let after = said.split("drawn").nth(1).unwrap();
    for off in ["\u{1b}[?1000l", "\u{1b}[?2004l", "\u{1b}[?1047l", "\u{1b}[?25h", "\u{1b}[0m"] {
        assert!(after.contains(off), "{off:?}: {after:?}");
    }
    let before = said.split("drawn").next().unwrap();
    // Every finished row is taken away for the one that stays.
    assert!(before.contains("Folder") && before.contains("Ready"), "{before:?}");
    assert!(after.contains("1 file") && after.contains("x.txt"), "{after:?}");
}
