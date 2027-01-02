//! From the word to the agent's first line.

use std::collections::HashMap;
use std::ffi::OsString;
use std::fs::File;
use std::io::IsTerminal as _;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::{Duration, Instant};

use jiff::Timestamp;
use rv_box::engine::{self, Boot, Engine, Size, Who};
use rv_box::homes;
use rv_box::ports::{self, Ports};
use rv_box::run::{self, Record, Run};
use rv_box::seat::Seat;
use rv_box::talk::Note;
use rv_box::terminal::Interrupt;
use rv_box::{Agent, Far, IMAGE_SIZE, Progress, ProjectCopy, Readiness, fetch, readiness};
use rv_browser::Browser;
use rv_core::{App, Error, Host, Paths, Result};
use rv_hooks::wiring::{self, above_projects};
use rv_keys::proxy::{OnReach, OnUse, Outside, Proxy, Use};
use rv_keys::store::{self, Store};
use rv_keys::{Lending, Loan, follow, session_environment};
use rv_mcp::{ForBox, Inside, Servers, Sorted};

use super::super::keys::uses::Recorder;
use super::super::run::{Calls, few};
use super::browser::{self, Gets, browser_line};
use super::inside::NAME_INSIDE;
use super::watch::Watcher;
use super::{COMPUTER, THIS_COMPUTER, project_name};
use crate::look::{self, Arrived, Mark, Stage, Step as Row, line, short};
use crate::screens::mcp;

/// How often rv looks for the box's next note.
const LOOK: Duration = Duration::from_millis(30);

/// What an agent is told of the terminal. The last two are how a person turns
/// Claude's full screen on or off outside.
const FOR_ITS_SCREEN: [&str; 6] = [
    "COLORTERM",
    "TERM_PROGRAM",
    "TERM_PROGRAM_VERSION",
    "NO_COLOR",
    "CLAUDE_CODE_NO_FLICKER",
    "CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN",
];

/// What a start needs to know.
pub(super) struct Start<'a> {
    pub(super) host: Host,
    pub(super) agent: Agent,
    pub(super) typed: &'a [OsString],
    pub(super) paths: &'a Paths,
    pub(super) project: &'a Path,
    /// The folder in it where the person is.
    pub(super) start_in: &'a Path,
    pub(super) stage: &'a Stage,
    pub(super) interrupt: &'a Interrupt,
}

/// A box in which the agent draws.
pub(super) struct Started {
    pub(super) run: Run,
    pub(super) record: Record,
    pub(super) engine: Engine,
    pub(super) child: Child,
    pub(super) watcher: Watcher,
    pub(super) began: Instant,
    pub(super) doors: Doors,
    /// Where the real keys went.
    pub(super) calls: Arc<Mutex<Calls>>,
    /// What the box has to do without, a line each.
    pub(super) wrong: Vec<String>,
}

/// The ways out of the box, for as long as this lives.
pub(super) struct Doors {
    /// To the pages that its programs serve.
    pub(super) ports: Option<Ports>,
    /// To its browser, which people may watch from here.
    pub(super) browser: Option<rv_browser::Running>,
    /// Gets the browser's files, once for this computer.
    pub(super) gets: Gets,
    /// To the MCP servers of this computer.
    pub(super) servers: Option<ForBox>,
    /// To everything else.
    pub(super) proxy: Proxy,
}

impl Started {
    /// What the agent's programs serve in the box opens at the same address
    /// here. Without it only that is missing, and the log of the box says why.
    fn open_ports(&mut self) {
        let words = [engine::GUARD_INSIDE, ports::WORD];
        let mut command = self.engine.beside_command(&self.run.name(), Who::Root, &words);
        if let Ok(said) = File::create(self.run.folder().join("ports.log")) {
            command.stderr(said);
            self.doors.ports = Ports::start(command).ok();
        }
    }
}

/// Why no agent started. Nothing in the project has changed.
#[derive(Debug)]
pub(super) enum NotStarted {
    /// The person stopped it. What is kept for the next start, if anything.
    Stopped(Option<String>),
    Failed {
        /// The step.
        label: &'static str,
        why: String,
        /// What is left, and what comes before the command to type.
        then: Option<(String, &'static str)>,
    },
}

impl NotStarted {
    /// The step it failed at. `None` when the person stopped it.
    pub(super) const fn step(&self) -> Option<&'static str> {
        match self {
            Self::Stopped(_) => None,
            Self::Failed { label, .. } => Some(label),
        }
    }
}

pub(super) type Step<T> = std::result::Result<T, NotStarted>;

/// The copy, and the keys that go with it.
struct Packed {
    copy: ProjectCopy,
    /// Those rv keeps for this project: the box sees them as variables.
    kept: Lending,
    /// Those of its `.env` files.
    in_files: Vec<Loan>,
    browser: Browser,
    /// Until the box holds it.
    seat: Option<Seat>,
    /// `2 keys`, `1 MCP server`
    says: Vec<String>,
    /// As [`Started::wrong`].
    wrong: Vec<String>,
}

impl Start<'_> {
    pub(super) fn begin(&self, others: usize) -> Step<Started> {
        let clock = Instant::now();
        let step = self.stage.step(COMPUTER, &format!("Checking {THIS_COMPUTER}"));
        let (computer, has_engine) = match readiness(self.paths) {
            Readiness::Ready { computer, has_engine } => (computer, has_engine),
            Readiness::No(why) => return Err(failed(COMPUTER, why)),
        };
        let size = rv_box::size(self.paths, others).map_err(at(COMPUTER))?;
        step.done(&format!("{computer} · ready for boxes"));

        let engine = Engine::installed(self.paths);
        let whole = self.stage.whole("Box", "Starting the box");
        let run = Run::begin(self.paths).map_err(at("Box"))?;
        let ready = self.prepare(&run, &engine, has_engine).and_then(|mut packed| {
            let made = homes::home(self.paths, self.host, self.project).map_err(at("Box"))?;
            // Held until the agent can draw.
            let turn = self.turn_to_start(&made.home)?;
            homes::share_sign_ins(self.paths, self.host, &made.home).map_err(at("Box"))?;
            packed.seat = Seat::take(self.paths, self.host, &made.home).map_err(at("Box"))?;
            packed.wrong.extend(made.put_aside.iter().flat_map(|aside| self.put_aside(aside)));
            if self.host == Host::Opencode
                && let Some(aside) = homes::opencode_aside(self.paths)
            {
                // Only for a moment: its sign-ins go to every project.
                let _ = std::fs::create_dir_all(run.folder().join("talk"));
                let _ = rv_box::before::lend(&aside, &run.talk());
            }
            Ok((packed, made, turn))
        });
        let (packed, made, _turn) = match ready {
            Ok(ready) => ready,
            Err(why) => {
                let _ = run.done();
                return Err(why);
            }
        };
        let says = packed.says.clone();
        let booted = self.boot(run, engine, packed, &made.home, size, whole.as_ref());
        if let Ok((started, _)) = &booted {
            // The box took its sign-ins, and the agent may not see its chats.
            rv_box::before::take_back(&started.run.talk());
        }
        let (started, signed_in) = booted?;
        if made.fills_programs {
            // The agent has not run yet: only its installer wrote there. Without
            // them the next project's box installs it too.
            let _ = homes::keep_programs(self.paths, self.host, &made.home);
        }
        drop(whole);
        let mut facts = vec!["micro-VM".to_owned()];
        facts.extend(says);
        facts.extend(signed_in.then(|| "signed in".to_owned()));
        let ready = line(Mark::Done, "Ready", &facts.join(" · "), &short(clock.elapsed()));
        let mut lines = vec![ready];
        lines.extend(started.wrong.iter().cloned());
        // Some agents draw right below.
        lines.push(String::new());
        self.stage.fold(&lines);
        // Until the agent names its window itself.
        let place = look::place(&self.project.join(self.start_in), self.paths.home());
        self.stage.title(&format!("{} · {place}", self.agent.program));
        Ok(started)
    }

    /// `◐ Home      Chats from earlier boxes are in ~/.rv/box/home-before/claude.`
    fn put_aside(&self, aside: &Path) -> Vec<String> {
        let place = look::place(aside, self.paths.home());
        let text = format!(
            "Each project's box has a home of its own now. Chats from earlier boxes are kept \
             in {place}, where no box sees them."
        );
        look::lines(Mark::Partly, "Home", &text)
    }

    /// `rv claude · 41%`, for a person who does something else meanwhile.
    pub(super) fn title(&self, how: &str) {
        self.stage.title(&format!("rv {} · {how}", self.agent.program));
    }

    /// The downloads and the copy, side by side, and then what depends on
    /// both.
    fn prepare(&self, run: &Run, engine: &Engine, has_engine: bool) -> Step<Packed> {
        let is_over = AtomicBool::new(false);
        std::thread::scope(|scope| {
            let got = scope.spawn(|| {
                let got = self.get(engine, has_engine, &is_over);
                is_over.fetch_or(got.is_err(), Ordering::Relaxed);
                got
            });
            let packed = self.pack(run);
            is_over.fetch_or(packed.is_err(), Ordering::Relaxed);
            let broke = |_| Err(failed("Image", "rv broke while it got the image.".to_owned()));
            let got = got.join().unwrap_or_else(broke);
            let packed = packed?;
            got?;
            if self.interrupt.is_typed() {
                return Err(NotStarted::Stopped(None));
            }
            Ok(packed)
        })
    }

    /// microsandbox and the image, once for this computer. One rv gets them,
    /// and others wait for it.
    fn get(&self, engine: &Engine, has_engine: bool, is_over: &AtomicBool) -> Step<()> {
        if has_engine && engine.has_image() {
            return Ok(());
        }
        let goes_on = || !self.interrupt.is_typed() && !is_over.load(Ordering::Relaxed);
        let mut arrived = Arrived::new();
        let turn = run::try_turn(self.paths, "engine").map_err(at("Image"))?;
        let _turn = if let Some(turn) = turn {
            turn
        } else {
            let step = self.stage.step("Image", "Another start gets the box, once for both");
            loop {
                arrived.now(engine.arrived(), IMAGE_SIZE);
                step.bar(&arrived);
                std::thread::sleep(Duration::from_millis(80));
                if !goes_on() {
                    return Err(NotStarted::Stopped(None));
                }
                if let Some(turn) = run::try_turn(self.paths, "engine").map_err(at("Image"))? {
                    break turn;
                }
            }
        };
        if !matches!(readiness(self.paths), Readiness::Ready { has_engine: true, .. }) {
            let step = self.stage.step("Engine", "Getting what boxes run on, only this once");
            let mut arrived = Arrived::new();
            let got = fetch::fetch(self.paths, &mut |now, all| {
                arrived.now(now, all);
                step.bar(&arrived);
                goes_on()
            });
            self.has_come("Engine", got, &arrived)?;
            step.done(&format!(
                "microsandbox {} · its files are the known ones",
                fetch::ENGINE_VERSION
            ));
        }
        if !engine.has_image() {
            let step = self.stage.step("Image", "Getting the box, only this once");
            let got = engine.pull(&mut |now, all| {
                arrived.now(now, all);
                step.bar(&arrived);
                self.title(&format!("{}%", arrived.percent()));
                goes_on()
            });
            self.has_come("Image", got, &arrived)?;
            let size =
                format!("{}.{} GB", IMAGE_SIZE / 1_000_000_000, IMAGE_SIZE / 100_000_000 % 10);
            step.done(&format!("{size}, only this once"));
        }
        Ok(())
    }

    /// Whether a download is whole, and otherwise what to say about it.
    fn has_come(&self, label: &'static str, got: Result<bool>, arrived: &Arrived) -> Step<()> {
        let why = match got {
            Ok(true) => return Ok(()),
            // Ctrl-C ends the program that downloads too, sometimes first.
            _ if self.interrupt.is_typed() => {
                return Err(NotStarted::Stopped(Some(format!("{} kept", arrived.of()))));
            }
            Ok(false) => return Err(NotStarted::Stopped(None)),
            Err(why) => why.to_string(),
        };
        let kept = "What arrived is kept.";
        let (why, then, say) = if is_disk_full(&why) {
            let why = format!("{THIS_COMPUTER}'s disk is full at {}", arrived.of());
            (why, kept.to_owned(), "Free some space, then")
        } else if is_offline(&why) {
            let why = format!("stopped at {} · no connection", arrived.of());
            let then = format!("{kept} Nothing on {THIS_COMPUTER} changed.");
            (why, then, "Back online? Pick it up")
        } else {
            (why, kept.to_owned(), "Try again")
        };
        Err(NotStarted::Failed { label, why, then: Some((then, say)) })
    }

    /// The copy of the project, and the keys, servers and browser it gets.
    fn pack(&self, run: &Run) -> Step<Packed> {
        let name = project_name(self.project);
        let step = self.stage.step("Folder", &format!("Copying {name}"));
        let progress = Arc::new(Progress::default());
        let far = Arc::clone(&progress);
        step.counts(move || match far.now() {
            Far::Found(0) => String::new(),
            Far::Found(files) => format!("{} found", look::count(files, "file", "files")),
            Far::Copied(copied, all) => {
                format!("{} of {}", look::count(copied, "", ""), look::count(all, "file", "files"))
            }
        });
        let copied = ProjectCopy::make_watched(self.project, run.folder(), &progress);
        let (copy, in_files) = copied.map_err(|why| self.not_copied(&why))?;
        step.done(&format!("{name} · {}", look::count(copy.files, "file", "files")));

        let step = self.stage.step("Keys", "Finding the keys this project uses");
        step.when_slow("A window is asking to use rv's keys: choose Always Allow.");
        let kept = self.kept_keys().map_err(at("Keys"))?;
        let names = names_of(kept.loans().iter().chain(&in_files));
        step.done(&match &*names {
            // rv knows no service that takes them.
            [] if !in_files.is_empty() => {
                let stay = look::count(in_files.len(), "stays here", "stay here");
                format!("{stay} · the box gets stand-ins")
            }
            [] => "none found".to_owned(),
            [one] => format!("{one} · the box gets a stand-in"),
            all => format!("{} · the box gets stand-ins", few(all)),
        });
        let keys = Some(names.len()).filter(|keys| *keys > 0);
        let mut says: Vec<_> =
            keys.map(|keys| look::count(keys, "key", "keys")).into_iter().collect();
        let servers = self.servers();
        says.extend(servers.map(|all| look::count(all, "MCP server", "MCP servers")));
        let mut wrong = missing(&copy.unread);
        wrong.extend(left_out(&copy.left_out));
        let (browser, is_wrong) = self.browser();
        wrong.extend(is_wrong.iter().map(|wrong| browser_line(wrong)));
        Ok(Packed { copy, kept, in_files, browser, seat: None, says, wrong })
    }

    /// `rv doctor` knows nothing about a folder.
    fn not_copied(&self, why: &Error) -> NotStarted {
        let why = look::plainly(why, self.paths.home());
        let say = if is_disk_full(&why) { "Free some space, then" } else { "Try again" };
        let then = format!("Nothing in {} changed.", project_name(self.project));
        NotStarted::Failed { label: "Folder", why, then: Some((then, say)) }
    }

    /// Says which MCP servers the box has. How many, when there are some.
    fn servers(&self) -> Option<usize> {
        let servers = Servers::at(self.paths.servers());
        let app = App::of(self.host)?;
        let Sorted { inside, outside } = Sorted::read(app, self.project, &servers);
        if inside.is_empty() && outside.is_empty() {
            return None;
        }
        let step = self.stage.step("Servers", "Finding your MCP servers");
        let mut found = Vec::new();
        found.extend((!inside.is_empty()).then(|| few(&inside)));
        found.extend((!outside.is_empty()).then(|| {
            let stay = if outside.len() == 1 { "stays" } else { "stay" };
            format!("{} {stay} out, to keep {THIS_COMPUTER} out of reach", few(&outside))
        }));
        step.done(&found.join(" · "));
        Some(inside.len()).filter(|servers| *servers > 0)
    }

    /// The person can swap them, or take them away, while the box is open.
    fn kept_keys(&self) -> Result<Lending> {
        let folder = self.paths.keys();
        let keys = store::known_in(&folder, self.project)?;
        if keys.is_empty() {
            return Ok(Vec::new().into());
        }
        let lend = || {
            let store: Arc<dyn Store> = store::open(&folder)?.into();
            let loans = keys.iter().map(|key| store::lend(store.as_ref(), key));
            let loans = loans.collect::<Result<_>>()?;
            Ok(follow(loans, &folder, Some(self.project), store))
        };
        // A Mac asks in a window of its own. Elsewhere the question for the
        // password may come here.
        if cfg!(target_os = "macos") {
            lend()
        } else {
            {
                // The sealed file asks for its password.
                let lines = usize::from(folder.join("values.age").exists());
                self.stage.hold(lines, lend)
            }
        }
    }

    /// Starts the box, and gives it back when the agent can draw.
    /// `whole` is the one row of a brief start.
    fn boot(
        &self,
        run: Run,
        engine: Engine,
        mut packed: Packed,
        home: &Path,
        size: Size,
        whole: Option<&Row>,
    ) -> Step<(Started, bool)> {
        let keys = names_of(packed.kept.loans().iter().chain(&packed.in_files));
        let copy = packed.copy.clone();
        let record = Record {
            host: self.host,
            started_at: Timestamp::now(),
            copy,
            keys,
            seat: packed.seat.as_ref().map(|seat| seat.number),
            home: Some(home.to_owned()),
        };
        let step = self.stage.step("Box", "Starting the micro-VM");
        let recorder = Recorder::new(self.paths, Some(self.host), Some(self.project.to_owned()))
            .in_box(&run.id);
        let calls = Arc::new(Mutex::new(Calls::recorded(recorder)));
        let booted = self.spawn(&run, &engine, &packed, &record, size, &calls);
        // The box holds it now, and nothing else that rv starts may.
        packed.seat = None;
        let (child, watcher, doors) = match booted {
            Ok(booted) => booted,
            Err(why) => {
                let _ = run.done();
                return Err(at("Box")(why));
            }
        };
        let began = Instant::now();
        let Packed { browser, wrong, .. } = packed;
        let mut started =
            Started { run, record, engine, child, watcher, began, doors, calls, wrong };
        match self.wait(&mut started, step, size, &browser, whole) {
            Ok(signed_in) => {
                started.doors.gets.begin();
                Ok((started, signed_in))
            }
            Err(why) => {
                // No agent ran, so there is no work.
                let _ = started.child.kill();
                let _ = started.child.wait();
                if started.run.end_box(&started.engine).is_ok() {
                    let _ = started.run.done();
                }
                started.watcher.dismiss();
                Err(why)
            }
        }
    }

    /// One start of an agent at a time installs it and writes its settings,
    /// and shares its sign-in.
    fn turn_to_start(&self, home: &Path) -> Step<File> {
        let program = home.join(".local/bin").join(self.agent.program);
        let at_start = format!("start-{}", self.host.word());
        let mut waits = None;
        loop {
            if let Some(turn) = run::try_turn(self.paths, &at_start).map_err(at("Box"))? {
                return Ok(turn);
            }
            waits.get_or_insert_with(|| {
                let doing = if program.symlink_metadata().is_err() {
                    "Another start is installing it, once for both"
                } else {
                    "Another start goes first"
                };
                self.stage.step(look::agent(self.host), doing)
            });
            if self.interrupt.is_typed() {
                return Err(NotStarted::Stopped(None));
            }
            std::thread::sleep(LOOK);
        }
    }

    fn spawn(
        &self,
        run: &Run,
        engine: &Engine,
        packed: &Packed,
        record: &Record,
        size: Size,
        calls: &Arc<Mutex<Calls>>,
    ) -> Result<(Child, Watcher, Doors)> {
        let home = &record.home(self.paths);
        let folder = run.folder().to_owned();
        let loans = packed.kept.clone().and(packed.in_files.iter().cloned()).told(move |now| {
            // Without it only a list of what is open is a little old.
            let _ = Record::lends(&folder, names_of(now));
        });
        let mut rooms = HashMap::new();
        let mut servers = None;
        let gets = Gets::new(self.paths, packed.browser.clone());
        if let Some(app) = App::of(self.host) {
            let mut around = mcp::around(app, Some(self.project), self.paths);
            let (engine, name) = (engine.clone(), run.name());
            let runs = move |words: &[&str]| engine.beside_command(&name, Who::Agent, words);
            around.inside = Some(Inside {
                browser: packed.browser.clone(),
                waits: gets.waits(),
                run: Arc::new(runs),
            });
            let (answers, room) = ForBox::start(app, self.project, self.paths, around)?;
            rooms.insert(rv_mcp::ROOM.to_owned(), room);
            servers = Some(answers);
        }
        let on_use = Self::on_use(calls);
        let reaches = Arc::clone(calls);
        let on_reach: OnReach = Arc::new(move |host: &str| {
            reaches.lock().unwrap_or_else(PoisonError::into_inner).reached(host);
        });
        let proxy =
            Proxy::start_for_box_reaching(loans, on_use, Outside::default(), rooms, on_reach)?;
        let names = proxy
            .names()
            .ok_or_else(|| Error::NotHere("rv cannot answer the box's names.".to_owned()))?;
        let trusted = run.folder().join("trusted.pem");
        std::fs::write(&trusted, proxy.trusted()).map_err(Error::file("Writing", &trusted))?;
        if let Ok(config) = std::fs::read(self.paths.config()) {
            run.talk().give_config(&config)?;
        }
        if let Some(look) = wiring::look(self.host, self.paths) {
            run.talk().give_look(&look)?;
        }
        let mut environment = session_environment(packed.kept.loans(), &proxy.url(), &trusted);
        environment = engine::trust_inside(environment, &trusted);
        environment.extend(self.environment());
        environment.push((NAME_INSIDE.to_owned(), run.id.clone().into()));
        environment.extend(browser::environment());
        environment.extend(packed.seat.as_ref().map(Seat::environment).unwrap_or_default());

        // The project may tell the agent to leave rv out. Inside a box rv can
        // say that it stays.
        let inside = Paths::from_binary(Path::new(engine::GUARD_INSIDE));
        let settings = run.folder().join("above-projects");
        let above = inside.and_then(|inside| above_projects(self.host, &inside));
        if let Some((_, text)) = &above {
            std::fs::write(&settings, text).map_err(Error::file("Writing", &settings))?;
        }

        let mut words: Vec<OsString> =
            [super::INSIDE, self.host.word(), engine::TALK_INSIDE, "--"].map(Into::into).to_vec();
        words.extend(self.agent.words(self.typed));
        let on_terminal = std::io::stdin().is_terminal() && std::io::stdout().is_terminal();
        // The box has the folder from its start, also when it is empty.
        let browser = fetch::browser(self.paths);
        std::fs::create_dir_all(&browser).map_err(Error::file("Making", &browser))?;
        let boot = Boot {
            name: run.name(),
            work: &packed.copy.work,
            start_in: self.start_in,
            home,
            talk: &run.folder().join("talk"),
            environment,
            trusted_file: &trusted,
            guard: &run.guard(self.paths)?,
            above_projects: above.as_ref().map(|(at, _)| (&*settings, *at)),
            browser: &browser,
            size,
            words,
            on_terminal,
        };
        let mut command = engine.start_command(&boot, &proxy, names);
        if on_terminal {
            // The agent's own errors come over its terminal. These are the
            // engine's, and would stand between the rows.
            let said = run.folder().join("engine.log");
            let file = File::create(&said).map_err(Error::file("Writing", &said))?;
            command.stderr(file);
        }
        run.write(record)?;
        let watcher = Watcher::start(self.paths, &run.id)?;
        let lock = run.box_lock()?;
        packed.seat.as_ref().map_or(Ok(()), Seat::hand_on)?;
        let child = command.spawn().map_err(|why| Error::Program {
            program: "msb".to_owned(),
            why: format!("could not be started: {}", rv_core::error::said(&why)),
        });
        drop(lock);
        Ok((child?, watcher, Doors { ports: None, browser: None, gets, servers, proxy }))
    }

    /// Reads the box's notes until the agent can draw.
    fn wait(
        &self,
        started: &mut Started,
        step: Row,
        size: Size,
        browser: &Browser,
        whole: Option<&Row>,
    ) -> Step<bool> {
        let name = look::agent(self.host);
        let talk = started.run.talk();
        let mut boots = Some(step);
        let mut draws = None;
        loop {
            // First whether it ended: the last note is there by then.
            let ended = started.child.try_wait();
            let note = talk.heard();
            if !matches!(note, None | Some(Note::Failed(_)))
                && let Some(step) = boots.take()
            {
                let (processors, memory) = (size.processors, size.memory / 1024);
                step.done(&format!("micro-VM · {processors} CPUs · {memory} GB"));
                started.start_browser(browser);
                started.open_ports();
                draws = Some(self.stage.step(name, &format!("Waiting for {name} to draw")));
            }
            match note {
                Some(Note::Ready { signed_in }) => {
                    if let Some(step) = draws.take() {
                        step.done(match self.host {
                            _ if signed_in => "signed in",
                            Host::Antigravity => "uses the API key of this project",
                            // It has models that need none.
                            Host::Opencode => "signs in with /connect · every box shares it",
                            _ => "asks you to sign in once · every box shares it",
                        });
                    }
                    return Ok(signed_in);
                }
                Some(Note::Failed(why)) => {
                    return Err(failed(name, look::plain(&why)));
                }
                Some(Note::Installing(host)) => {
                    let doing = format!("Installing {}, once for every box", look::agent(host));
                    for step in draws.iter().chain(whole) {
                        step.doing(&doing);
                        step.when_slow("On a slow line its download takes some minutes.");
                    }
                }
                _ => {}
            }
            match ended {
                Ok(None) => std::thread::sleep(LOOK),
                Ok(Some(_)) if self.interrupt.is_typed() || boots.is_none() => {
                    return Err(NotStarted::Stopped(None));
                }
                Ok(Some(_)) => return Err(failed("Box", engine_said(&started.run))),
                Err(why) => return Err(failed("Box", why.to_string())),
            }
        }
    }

    /// Who the agent is in there, and what its terminal can do.
    fn environment(&self) -> Vec<(String, OsString)> {
        let home = rv_box::HOME_INSIDE;
        let mut all: Vec<(String, OsString)> = [
            ("HOME", home.to_owned()),
            ("USER", "rv".to_owned()),
            ("LANG", "C.UTF-8".to_owned()),
            ("NPM_CONFIG_PREFIX", format!("{home}/.local")),
            (
                "PATH",
                format!(
                    "{home}/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
                ),
            ),
        ]
        .map(|(name, value)| (name.to_owned(), value.into()))
        .to_vec();
        // The image knows these. Another one, and nothing would be drawn.
        let term = std::env::var("TERM").unwrap_or_default();
        let is_known = ["xterm", "xterm-256color", "screen-256color", "tmux-256color"];
        let term = if is_known.contains(&&*term) { &term } else { "xterm-256color" };
        all.push(("TERM".to_owned(), term.into()));
        for name in FOR_ITS_SCREEN {
            all.extend(std::env::var_os(name).map(|value| (name.to_owned(), value)));
        }
        all.extend(time_zone().map(|zone| ("TZ".to_owned(), zone.into())));

        let mut git = vec![("safe.directory".to_owned(), "*".to_owned())];
        for name in ["user.name", "user.email"] {
            git.extend(git_setting(self.project, name).map(|value| (name.to_owned(), value)));
        }
        all.push(("GIT_CONFIG_COUNT".to_owned(), git.len().to_string().into()));
        for (at, (name, value)) in git.into_iter().enumerate() {
            all.push((format!("GIT_CONFIG_KEY_{at}"), name.into()));
            all.push((format!("GIT_CONFIG_VALUE_{at}"), value.into()));
        }
        all
    }

    fn on_use(calls: &Arc<Mutex<Calls>>) -> OnUse {
        let calls = Arc::clone(calls);
        Arc::new(move |one: Use| {
            calls.lock().unwrap_or_else(PoisonError::into_inner).saw(&one);
        })
    }
}

/// The variables of the keys that go to a service, each once.
fn names_of<'a>(loans: impl IntoIterator<Item = &'a Loan>) -> Vec<String> {
    let mut names: Vec<String> = Vec::new();
    for loan in loans.into_iter().filter(|loan| !loan.key.sites.is_empty() && !loan.is_taken) {
        if !names.contains(&loan.key.name) {
            names.push(loan.key.name.clone());
        }
    }
    names
}

/// `◐ Folder    rv can't read data/db and 2 more. The box starts without them.`
fn missing(unread: &[PathBuf]) -> Vec<String> {
    let [first, more @ ..] = unread else { return Vec::new() };
    let first = look::plain(&first.display().to_string());
    let text = match more.len() {
        0 => format!("rv can't read {first}. The box starts without it."),
        more => format!("rv can't read {first} and {more} more. The box starts without them."),
    };
    look::lines(Mark::Partly, "Folder", &text)
}

/// `◐ Folder    data/app.db and 2 more stay out, for their keys`
fn left_out(files: &[PathBuf]) -> Vec<String> {
    let [first, more @ ..] = files else { return Vec::new() };
    let first = look::plain(&first.display().to_string());
    let text = match more.len() {
        0 => format!("{first} stays out, for its keys"),
        more => format!("{first} and {more} more stay out, for their keys"),
    };
    look::lines(Mark::Partly, "Folder", &text)
}

fn failed(label: &'static str, why: String) -> NotStarted {
    NotStarted::Failed { label, why, then: None }
}

fn at(label: &'static str) -> impl Fn(Error) -> NotStarted {
    move |why| failed(label, why.to_string())
}

/// Why the box did not start, as the engine says it.
fn engine_said(run: &Run) -> String {
    let said = std::fs::read(run.folder().join("engine.log")).unwrap_or_default();
    let said = String::from_utf8_lossy(&said);
    let said = console::strip_ansi_codes(&said);
    // Its advice names a program that nobody has.
    let mut lines = said.lines().map(|line| line.trim_start_matches([' ', '→']).trim());
    let line = lines.rfind(|line| !line.is_empty() && !line.contains("`msb "));
    let line = line.map(|line| line.trim_start_matches("error: ").trim_start_matches("other: "));
    format!("the box did not start: {}", look::plain(line.unwrap_or("it did not say why")))
}

pub(super) fn is_disk_full(why: &str) -> bool {
    let why = why.to_lowercase();
    ["no space left", "disk is full", "not enough space", "enospc"].iter().any(|w| why.contains(w))
}

pub(super) fn is_offline(why: &str) -> bool {
    let why = why.to_lowercase();
    ["resolve", "connect", "timed out", "timeout", "network", "dns", "unreachable", "too slow"]
        .iter()
        .any(|w| why.contains(w))
}

/// `Europe/Berlin`
fn time_zone() -> Option<String> {
    let link = std::fs::read_link("/etc/localtime").ok()?;
    link.to_str()?.split_once("zoneinfo/").map(|(_, zone)| zone.to_owned())
}

fn git_setting(project: &Path, name: &str) -> Option<String> {
    let mut git = Command::new("git");
    git.arg("-C").arg(project).args(["config", name]).stderr(Stdio::null());
    let output = git.output().ok().filter(|output| output.status.success())?;
    let value = String::from_utf8(output.stdout).ok()?.trim().to_owned();
    (!value.is_empty()).then_some(value)
}
