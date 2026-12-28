//! The service in the box, seen from outside: its input and output.
//!
//! What it says goes to three places: answers to the agent that asked,
//! sign-ins to the disk, and the rest to the people who watch. None of them
//! can hold up the others.

use std::collections::{BTreeSet, HashMap};
use std::io::{self, BufReader, Write as _};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdout, Command, Stdio};
use std::sync::mpsc::{Receiver, Sender, SyncSender, channel, sync_channel};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::Duration;

use rv_core::{Error, Result};
use serde_json::{Map, Value, json};

use crate::lines::{self, Listener};
use crate::{CHROME, LONGEST, Logins, MOUNT, Site};

/// What `rv browser` connects to, in the folder of a run.
pub const SOCKET: &str = "browser.sock";

/// The words after `python3 -I -c`: the program itself is the first line of
/// its input, because it is long, and everybody in the box can read the words
/// that a program was started with.
const LOADER: &str = "import json, sys\n\
     exec(compile(json.loads(sys.stdin.readline()), 'rv-browser', 'exec'))";

const PROGRAM: &str = concat!(
    include_str!("../service/chromium.py"),
    "\n",
    include_str!("../service/tools.py"),
    "\n",
    include_str!("../service/logins.py"),
    "\n",
    include_str!("../service/serving.py"),
);

/// Whom Chromium runs as in the box: nobody else there is this user.
const CHROMIUM_USER: u32 = 1900;

/// How long the service may take to come up. Chromium starts later, when it
/// is first used.
const TO_START: Duration = Duration::from_secs(20);
const TO_END: Duration = Duration::from_secs(3);

/// What one agent may say at once. A page's text goes the other way.
const LONGEST_ASKED: usize = 4 * 1024 * 1024;

/// What a person may do who watches: everything but reading a sign-in.
const MAY_SAY: [&str; 14] = [
    "seen", "take", "give", "done", "cancel", "mouse", "wheel", "key", "text", "open", "back",
    "answer", "share", "forget",
];

/// The program and words that start the service in a box, as its `root`. By
/// its full path: the agent chooses what the plain word leads to.
#[must_use]
pub fn program() -> [&'static str; 4] {
    ["/usr/bin/python3", "-I", "-c", LOADER]
}

/// The tools an agent gets, as MCP lists them.
///
/// # Panics
///
/// Never: a test reads the same file.
#[must_use]
pub fn tools() -> Value {
    serde_json::from_str(include_str!("../service/tools.json")).unwrap_or_default()
}

/// The browser of one box. Every copy of this is the same browser.
#[derive(Clone)]
pub struct Browser(Arc<Inner>);

struct Inner {
    logins: Logins,
    /// Those that the box gets at its start.
    signed_in: Map<String, Value>,
    state: Mutex<State>,
    changed: Condvar,
}

#[derive(Default)]
struct State {
    phase: Phase,
    /// To the service. Without it, the service ends.
    says: Option<SyncSender<Vec<u8>>>,
    child: Option<Child>,
    /// Who hears its answers, and who watches. No number is given twice.
    agents: HashMap<u64, Listener>,
    watchers: HashMap<u64, Listener>,
    last: u64,
    /// The sites it is signed in to now.
    sites: BTreeSet<String>,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
enum Phase {
    /// The box does not run yet, or the service starts.
    #[default]
    Waiting,
    Ready,
    Gone,
}

impl Browser {
    /// The browser of a box that is about to start, with the sign-ins of its
    /// project.
    ///
    /// # Errors
    ///
    /// When there are sign-ins, and their key is not to be had.
    pub fn new(logins: Logins) -> Result<Self> {
        let signed_in = logins.all()?;
        Ok(Self::with(logins, signed_in))
    }

    /// The same without any sign-in of before.
    #[must_use]
    pub fn signed_out(logins: Logins) -> Self {
        Self::with(logins, Map::new())
    }

    fn with(logins: Logins, signed_in: Map<String, Value>) -> Self {
        let state = State { sites: signed_in.keys().cloned().collect(), ..State::default() };
        let (state, changed) = (Mutex::new(state), Condvar::new());
        Self(Arc::new(Inner { logins, signed_in, state, changed }))
    }

    /// The sites it is signed in to.
    #[must_use]
    pub fn sites(&self) -> Vec<String> {
        self.0.state().sites.iter().cloned().collect()
    }

    /// What an agent should know about it.
    #[must_use]
    pub fn about(&self) -> String {
        let signed_in = match &*self.sites() {
            [] => String::new(),
            sites => format!(" The person signed it in to: {}.", sites.join(", ")),
        };
        format!(
            "This box has a browser of its own, on its own screen. Use it to look at and test web \
             pages that you build, on localhost, and to read the web.{signed_in} A page that you \
             serve on a port from 1024 to 32767 opens at the same http://localhost address in the \
             person's own browser too, while your server runs; no other program there gets in. \
             Playwright and Puppeteer find a Chrome in this box too, as channel 'chrome', at {CHROME}; it has no \
             window and none of the sign-ins. If a site needs a login, ask the person to run \
             `{} browser share <site>` on their computer; never ask for a password.",
            rv_core::paths::COMMAND_NAME
        )
    }

    /// Starts the service, once the box runs. `command` runs [`program`] in
    /// there. `trusts` are the hashes of the public keys that rv itself
    /// answers with, at the sites of lent keys. At `socket`, people watch.
    ///
    /// # Errors
    ///
    /// When it cannot be started. Agents then hear that there is no browser.
    pub fn start(&self, command: Command, trusts: &[&str], socket: &Path) -> Result<Running> {
        match self.begin(command, trusts, socket) {
            Ok(()) => Ok(Running(self.clone())),
            Err(why) => {
                self.0.gone();
                Err(why)
            }
        }
    }

    fn begin(&self, mut command: Command, trusts: &[&str], socket: &Path) -> Result<()> {
        let failed = |why: io::Error| Error::Program {
            program: "The box's browser".to_owned(),
            why: format!("could not be started: {why}"),
        };
        let door = UnixListener::bind(socket).map_err(Error::file("Opening", socket))?;
        let mut child =
            command.stdin(Stdio::piped()).stdout(Stdio::piped()).spawn().map_err(failed)?;
        let (Some(mut input), Some(output)) = (child.stdin.take(), child.stdout.take()) else {
            return Err(failed(io::ErrorKind::BrokenPipe.into()));
        };
        let (says, waiting) = sync_channel::<Vec<u8>>(64);
        let first = lines::line(&json!(PROGRAM));
        let setup = lines::line(&json!({
            "mount": MOUNT, "command": rv_core::paths::COMMAND_NAME, "user": CHROMIUM_USER,
            "trusts": trusts, "logins": self.0.signed_in, "tools": tools(),
        }));
        {
            let mut state = self.0.state();
            state.child = Some(child);
            state.says = Some(says);
        }
        let named = |name: &str| thread::Builder::new().name(name.to_owned());
        named("rv-browser-in")
            .spawn(move || {
                let all = [first, setup].into_iter().chain(waiting);
                for line in all {
                    if input.write_all(&line).and_then(|()| input.flush()).is_err() {
                        break;
                    }
                }
            })
            .map_err(failed)?;
        let (keep, kept) = channel();
        let inner = Arc::clone(&self.0);
        named("rv-browser-keep").spawn(move || inner.keep(kept)).map_err(failed)?;
        let inner = Arc::clone(&self.0);
        named("rv-browser").spawn(move || inner.hear(output, &keep)).map_err(failed)?;
        let (inner, socket) = (Arc::clone(&self.0), socket.to_owned());
        named("rv-browser-door").spawn(move || inner.welcome(&door, socket)).map_err(failed)?;
        Ok(())
    }

    /// Its files are on this computer now, and so in the box. The service
    /// looks for them again.
    pub fn has_come(&self) {
        self.0.say(&json!({"do": "come"}));
    }

    /// A connection for one agent, on which the browser is an MCP server.
    /// Waits until the service is there.
    ///
    /// # Errors
    ///
    /// When it does not come up, or is gone.
    pub fn connect(&self, agent: &str) -> Result<UnixStream> {
        let state = self.0.state();
        let waits = |state: &mut State| state.phase == Phase::Waiting;
        let waited = self.0.changed.wait_timeout_while(state, TO_START, waits);
        let (state, _) = waited.unwrap_or_else(PoisonError::into_inner);
        let phase = state.phase;
        drop(state);
        if phase != Phase::Ready {
            return Err(Error::NotHere("The box's browser is not running.".to_owned()));
        }
        let failed = |why| Error::file("Opening", Path::new("the box's browser"))(why);
        let (mine, theirs) = UnixStream::pair().map_err(failed)?;
        let listener = Listener::new(&mine).map_err(failed)?;
        let seat = {
            let mut state = self.0.state();
            state.last += 1;
            let seat = state.last;
            state.agents.insert(seat, listener);
            seat
        };
        self.0.say(&json!({"do": "agent", "seat": seat, "name": agent}));
        let inner = Arc::clone(&self.0);
        let spawned = thread::Builder::new().name("rv-browser-agent".to_owned()).spawn(move || {
            let mut asks = BufReader::new(mine);
            while let Some(line) = lines::next(&mut asks, LONGEST_ASKED) {
                let Ok(say) = serde_json::from_slice::<Value>(&line) else { continue };
                if !inner.say(&json!({"do": "ask", "seat": seat, "say": say})) {
                    break;
                }
            }
            inner.state().agents.remove(&seat);
            inner.say(&json!({"do": "gone", "seat": seat}));
        });
        spawned.map_err(failed)?;
        Ok(theirs)
    }
}

/// The service of a box that runs. Dropping it ends the service, and waits
/// for that.
#[derive(Debug)]
#[must_use]
pub struct Running(Browser);

impl Drop for Running {
    fn drop(&mut self) {
        let inner = &self.0.0;
        let mut state = inner.state();
        // It ends when nobody can say anything to it any more.
        state.says = None;
        let runs = |state: &mut State| state.phase != Phase::Gone;
        let waited = inner.changed.wait_timeout_while(state, TO_END, runs);
        drop(waited);
        inner.gone();
    }
}

impl std::fmt::Debug for Browser {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Browser").field("phase", &self.0.state().phase).finish_non_exhaustive()
    }
}

impl Inner {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Tells the service something. `false` when it is gone. This may wait,
    /// so nobody calls it with the state in hand, and the thread that hears
    /// the service never does.
    fn say(&self, what: &Value) -> bool {
        let says = self.state().says.clone();
        says.is_some_and(|says| says.send(lines::line(what)).is_ok())
    }

    fn tell_watchers(&self, line: Vec<u8>) {
        let line: Arc<[u8]> = line.into();
        self.state().watchers.values().for_each(|watcher| watcher.tell(&line));
    }

    /// Reads what the service says, until it ends.
    fn hear(&self, output: ChildStdout, keep: &Sender<Value>) {
        let mut output = BufReader::with_capacity(256 * 1024, output);
        while let Some(line) = lines::next(&mut output, LONGEST) {
            // Pictures are most of it, and nobody here looks at them.
            if line.starts_with(b"{\"frame\"") {
                self.tell_watchers(line);
                continue;
            }
            let Ok(mut said) = serde_json::from_slice::<Value>(&line) else { continue };
            if let Some(answer) = said.get_mut("answer") {
                let seat = answer.get("seat").and_then(Value::as_u64).unwrap_or_default();
                let words =
                    lines::line(&answer.get_mut("say").map(Value::take).unwrap_or_default());
                if let Some(agent) = self.state().agents.get(&seat) {
                    agent.tell(&words.into());
                }
            } else if said.get("ready").is_some() {
                self.state().phase = Phase::Ready;
                self.changed.notify_all();
            } else if ["keep", "shared", "forgot"].iter().any(|kind| said.get(kind).is_some()) {
                // In order, and the key store may take its time.
                let _ = keep.send(said);
            } else {
                self.tell_watchers(line);
            }
        }
        self.gone();
    }

    /// Nobody will hear from the service again.
    fn gone(&self) {
        let child = {
            let mut state = self.state();
            state.phase = Phase::Gone;
            state.says = None;
            state.agents.clear();
            state.watchers.clear();
            state.child.take()
        };
        if let Some(mut child) = child {
            let _ = child.kill();
            let _ = child.wait();
        }
        self.changed.notify_all();
    }

    /// Writes sign-ins down, and tells those who watch when it is done.
    fn keep(&self, all: Receiver<Value>) {
        // Sites whose sign-in only this box has, and why.
        let mut lost: HashMap<String, String> = HashMap::new();
        for mut said in all {
            if let Some(kept) = said.get_mut("keep") {
                let Some(site) = kept.get("site").and_then(Value::as_str).and_then(Site::parse)
                else {
                    continue;
                };
                let login = kept.get_mut("login").map(Value::take).unwrap_or_default();
                let is_new = kept.get("new").is_some();
                let done = if login.is_null() {
                    self.logins.forget(&site)
                } else {
                    self.logins.keep(&site, login, is_new)
                };
                match done {
                    Ok(()) => _ = lost.remove(site.name()),
                    Err(why) => _ = lost.insert(site.name().to_owned(), why.to_string()),
                }
                continue;
            }
            let site = said.get("shared").or_else(|| said.get("forgot")).and_then(Value::as_str);
            if let Some(site) = site {
                let mut state = self.state();
                if said.get("shared").is_some() {
                    state.sites.insert(site.to_owned());
                } else {
                    state.sites.remove(site);
                }
            }
            let why = site.and_then(|site| lost.get(site)).cloned();
            if let (Some(why), Some(said)) = (why, said.as_object_mut()) {
                said.insert("lost".to_owned(), why.into());
            }
            self.tell_watchers(lines::line(&said));
        }
    }

    /// Lets in the people who watch, until the service is gone.
    fn welcome(self: &Arc<Self>, door: &UnixListener, socket: PathBuf) {
        // Accepting has no end of its own, so somebody knocks.
        let inner = Arc::clone(self);
        let knocks = move || {
            let runs = |state: &mut State| state.phase != Phase::Gone;
            drop(inner.changed.wait_while(inner.state(), runs));
            let _ = UnixStream::connect(&socket);
            let _ = std::fs::remove_file(&socket);
        };
        if thread::Builder::new().name("rv-browser-end".to_owned()).spawn(knocks).is_err() {
            return;
        }
        for visitor in door.incoming() {
            if self.state().phase == Phase::Gone {
                return;
            }
            let Ok(visitor) = visitor else { continue };
            let inner = Arc::clone(self);
            let _ = thread::Builder::new()
                .name("rv-browser-watcher".to_owned())
                .spawn(move || inner.show(visitor));
        }
    }

    /// One person watches, and may take over.
    fn show(&self, visitor: UnixStream) {
        let Ok(listener) = Listener::new(&visitor) else { return };
        let id = {
            let mut state = self.state();
            if state.phase == Phase::Gone {
                return;
            }
            state.last += 1;
            let id = state.last;
            state.watchers.insert(id, listener);
            id
        };
        self.say(&json!({"do": "hello"}));
        let mut typed = BufReader::new(visitor);
        while let Some(line) = lines::next(&mut typed, LONGEST_ASKED) {
            let Ok(words) = serde_json::from_slice::<Value>(&line) else { continue };
            let does = words.get("do").and_then(Value::as_str).unwrap_or_default();
            if MAY_SAY.contains(&does) && !self.say(&words) {
                break;
            }
        }
        self.state().watchers.remove(&id);
        self.say(&json!({"do": "bye"}));
    }
}

#[cfg(test)]
mod tests;
