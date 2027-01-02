//! Anonymous counts of how rv is used, for the people who make it.
//!
//! Everything that is ever sent is made in this file: a random id, names of
//! rv's own commands, rules, packs and agents, and numbers. Never a command,
//! a path, a name or a key. The events are those of the Swift rv, so that one
//! page shows both; `product` tells them apart.
//!
//! No daemon counts. The counts come from rv's own log once a day, in a
//! process that nobody waits for. What could not be sent waits in a small
//! file for the next time.
//!
//! Nothing is written or sent without a key in the build, inside a box, when
//! the person or their environment says no, and before `rv setup` has said
//! that it happens.

use std::collections::BTreeMap;
use std::fs::{self, File, OpenOptions};
use std::io::Write as _;
use std::os::unix::fs::{DirBuilderExt as _, OpenOptionsExt as _};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};
use std::time::{Duration, SystemTime};

use jiff::Timestamp;
use jiff::tz::TimeZone;
use rv_core::{Config, Error, Host, Paths, Result};
use rv_hooks::wiring::{self, Wired};
use rv_log::{Event, Log};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use crate::args::{self, Browser, Keys, Mcp};
use crate::screens::boxed;
use crate::{hook, person};

/// The project's key, which can only add events. `release/build.sh` gets it
/// from the environment. A test must never send with it.
const KEY: Option<&str> =
    if cfg!(debug_assertions) { None } else { option_env!("RV_POSTHOG_API_KEY") };
const PLACE: &str = "https://us.i.posthog.com";

/// How often rv looks whether there is something to send.
const BETWEEN: Duration = Duration::from_secs(60 * 60);
/// As much as may wait: a computer without internet forgets the oldest.
const MOST_WAITING: usize = 200;
/// Of the names of commands. More than a year of a busy person's.
const MOST_NAMES: u64 = 64 * 1024;

/// Why nothing is sent.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Off {
    /// Nobody would get it: this build has no key.
    NoKey,
    InABox,
    /// This variable says so.
    Environment(&'static str),
    /// `rv analytics off`.
    Choice,
}

pub(crate) fn off(paths: &Paths) -> Option<Off> {
    if key().is_none() {
        return Some(Off::NoKey);
    }
    if boxed::is_inside(paths) {
        return Some(Off::InABox);
    }
    if let Some(name) = said_no(|name| std::env::var(name).ok()) {
        return Some(Off::Environment(name));
    }
    // A file that cannot be read may hold a no.
    let config = Config::load(&paths.config());
    let is_on = config.is_ok_and(|config| config.analytics.is_none_or(|choice| choice.enabled));
    (!is_on).then_some(Off::Choice)
}

/// The key to send with, and where to. The environment's are for tests.
fn key() -> Option<String> {
    let given = std::env::var("RV_POSTHOG_API_KEY").ok();
    given.or_else(|| KEY.map(str::to_owned)).filter(|key| !key.is_empty())
}

fn said_no(read: impl Fn(&str) -> Option<String>) -> Option<&'static str> {
    if read("DO_NOT_TRACK").is_some_and(|value| !value.is_empty() && value != "0") {
        return Some("DO_NOT_TRACK");
    }
    let ours = read("RV_ANALYTICS").unwrap_or_default().to_lowercase();
    ["0", "false", "off", "no"].contains(&&*ours).then_some("RV_ANALYTICS")
}

/// What rv remembers about this installation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct State {
    /// Random, and not from anything on this computer.
    id: String,
    /// When `rv setup` first ended well.
    #[serde(default)]
    installed: Option<Timestamp>,
    #[serde(default)]
    has_sent_first_stop: bool,
    /// The day of the last daily event.
    #[serde(default)]
    day: String,
    /// The log is counted up to here, and up to the line with this id.
    counted: Timestamp,
    #[serde(default)]
    last: Option<String>,
}

impl State {
    fn file(paths: &Paths) -> PathBuf {
        paths.analytics().join("state.json")
    }

    fn read(paths: &Paths) -> Option<Self> {
        serde_json::from_slice(&fs::read(Self::file(paths)).ok()?).ok()
    }

    fn write(&self, paths: &Paths) -> Result<()> {
        let (file, folder) = (Self::file(paths), paths.analytics());
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&folder)
            .map_err(Error::file("Making", &folder))?;
        let new = file.with_extension("new");
        fs::write(&new, json!(self).to_string()).map_err(Error::file("Writing", &new))?;
        fs::rename(&new, &file).map_err(Error::file("Writing", &file))
    }
}

/// Whether the person has yet to hear that rv counts. Until they have, it
/// does not.
pub(crate) fn is_news(paths: &Paths) -> bool {
    off(paths).is_none() && State::read(paths).is_none()
}

/// The person has heard it. `is_new` is whether rv was just installed.
pub(crate) fn begin(is_new: bool, paths: &Paths) -> Result<()> {
    let now = Timestamp::now();
    let state = State {
        id: installer_id().unwrap_or_else(random_id),
        installed: is_new.then_some(now),
        has_sent_first_stop: false,
        day: String::new(),
        counted: now,
        last: None,
    };
    state.write(paths)?;
    let _ = fs::write(looked(paths), "\n");
    if is_new {
        tell(&What::Install, paths);
    }
    Ok(())
}

/// Forgets all of it: also the id, and what waits.
pub(crate) fn forget(paths: &Paths) -> Result<()> {
    match fs::remove_dir_all(paths.analytics()) {
        Err(why) if why.kind() != std::io::ErrorKind::NotFound => {
            Err(Error::file("Deleting", &paths.analytics())(why))
        }
        _ => Ok(()),
    }
}

/// The id of `install.sh`, when it counted its own start.
fn installer_id() -> Option<String> {
    let id = std::env::var("RV_ANALYTICS_ID").ok()?.to_lowercase();
    let parts: Vec<usize> = id.split('-').map(str::len).collect();
    let is_hex = id.chars().all(|c| c == '-' || c.is_ascii_hexdigit());
    (is_hex && parts == [8, 4, 4, 4, 12]).then_some(id)
}

/// A random UUID.
fn random_id() -> String {
    let mut bytes = [0_u8; 16];
    // Without chance there is no id that is nobody's.
    if getrandom::fill(&mut bytes).is_err() {
        return "none".to_owned();
    }
    let number = u128::from_be_bytes(bytes) & !(0xf << 76) & !(0x3 << 62) | (4 << 76) | (2 << 62);
    let hex = format!("{number:032x}");
    let part = |from: usize, to: usize| hex.get(from..to).unwrap_or_default();
    [part(0, 8), part(8, 12), part(12, 16), part(16, 20), part(20, 32)].join("-")
}

/// One event. What is in it is all there is to it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum What {
    /// `rv setup` ended well for the first time.
    Install,
    /// A box was started: whether the agent came up, how many seconds that
    /// took, and otherwise at which step it ended.
    Box {
        host: Host,
        came_up: std::result::Result<u64, Option<&'static str>>,
    },
    /// The first stop of this installation.
    FirstStop {
        rule: Option<String>,
        minutes: Option<i64>,
    },
    Day(Day),
    Uninstall {
        days: Option<i64>,
    },
}

/// Counts since the last day that was sent.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct Day {
    ran: usize,
    stopped: usize,
    /// Stopped because rv could not finish reading them.
    unread: usize,
    packs: Vec<String>,
    hosts: Vec<(Host, &'static str)>,
    /// How often each of rv's own commands was typed.
    commands: BTreeMap<String, usize>,
}

impl What {
    const fn name(&self) -> &'static str {
        match self {
            Self::Install => "install",
            Self::Box { .. } => "box_start",
            Self::FirstStop { .. } => "first_stop",
            Self::Day(_) => "daily_active",
            Self::Uninstall { .. } => "uninstall",
        }
    }

    fn properties(&self) -> Map<String, Value> {
        let mut all = Map::new();
        let mut put = |name: &str, value: Value| {
            if !value.is_null() {
                all.insert(name.to_owned(), value);
            }
        };
        match self {
            Self::Install => {}
            Self::Box { host, came_up } => {
                put("agent", json!(host.word()));
                put("wall", json!("linux"));
                match came_up {
                    Ok(seconds) => {
                        put("result", json!("ready"));
                        put("seconds", json!(seconds));
                    }
                    Err(None) => put("result", json!("cancelled")),
                    Err(Some(step)) => {
                        put("result", json!("failed"));
                        put("failure", json!(word(step)));
                    }
                }
            }
            Self::FirstStop { rule, minutes } => {
                // `git:discard-changes`, as the Swift rv writes them.
                let rule = rule.as_deref().map(|rule| word(&rule.replace('/', ":")));
                put("rule", json!(rule.unwrap_or_else(|| "unread".to_owned())));
                put("minutes_since_install", json!(minutes));
            }
            Self::Day(day) => {
                put("allow_count", json!(day.ran));
                put("deny_count", json!(day.stopped));
                put("indeterminate_count", json!(day.unread));
                let packs: Vec<String> = day.packs.iter().map(|pack| word(pack)).collect();
                put("enabled_packs", json!(packs));
                for (host, stands) in &day.hosts {
                    put(&format!("host_{}", host.word()), json!(stands));
                }
                for (name, count) in &day.commands {
                    put(&format!("cmd_{}", word(name).replace(['.', ':', '-'], "_")), json!(count));
                }
            }
            Self::Uninstall { days } => put("days_since_install", json!(days)),
        }
        all
    }

    /// The event as PostHog wants it.
    fn event(&self, id: &str, at: Timestamp) -> Value {
        let mut properties = Map::new();
        let (version, build) = system();
        for (name, value) in [
            ("distinct_id", json!(id)),
            // Nobody's profile, and no place looked up. Whether the address that a
            // request comes from is kept is a setting of the project there.
            ("$process_person_profile", json!(false)),
            ("$geoip_disable", json!(true)),
            ("$ip", json!("0.0.0.0")),
            ("product", json!(rv_core::paths::COMMAND_NAME)),
            ("rv_version", json!(env!("CARGO_PKG_VERSION"))),
            ("os", json!(std::env::consts::OS)),
            ("arch", json!(std::env::consts::ARCH)),
            // The Swift rv's names, also on Linux.
            ("macos_version", json!(version)),
            ("macos_build", json!(build)),
        ] {
            properties.insert(name.to_owned(), value);
        }
        properties.extend(self.properties());
        json!({
            "event": self.name(),
            // What is sent twice counts once.
            "uuid": random_id(),
            "timestamp": at.to_string(),
            "properties": properties,
        })
    }
}

/// Only letters, digits and `. _ : -` leave, whoever made the text.
fn word(text: &str) -> String {
    const LONGEST: usize = 64;
    let safe = |c: char| if c.is_ascii_alphanumeric() || "._:-".contains(c) { c } else { '_' };
    text.to_lowercase().chars().take(LONGEST).map(safe).collect()
}

/// The version of macOS and its build, or of Linux.
fn system() -> (String, String) {
    if cfg!(target_os = "macos") {
        let list = "/System/Library/CoreServices/SystemVersion.plist";
        let text = fs::read_to_string(list).unwrap_or_default();
        let value = |key: &str| {
            let (_, rest) = text.split_once(&format!("<key>{key}</key>"))?;
            let (_, rest) = rest.split_once("<string>")?;
            rest.split_once("</string>").map(|(value, _)| word(value))
        };
        let value = |key| value(key).unwrap_or_else(|| "unknown".to_owned());
        return (value("ProductVersion"), value("ProductBuildVersion"));
    }
    // Only the number: who builds a kernel can call it anything.
    let text = fs::read_to_string("/proc/sys/kernel/osrelease").unwrap_or_default();
    let number: String = text.chars().take_while(|c| c.is_ascii_digit() || *c == '.').collect();
    let number = if number.is_empty() { "unknown".to_owned() } else { number };
    (number.clone(), number)
}

fn waiting(paths: &Paths) -> PathBuf {
    paths.analytics().join("waiting.jsonl")
}

fn typed(paths: &Paths) -> PathBuf {
    paths.analytics().join("commands")
}

/// Adds a line with a single write, which stays whole beside another rv's.
fn add_line(file: &Path, line: &str) -> std::io::Result<()> {
    let mut file = OpenOptions::new().append(true).create(true).mode(0o600).open(file)?;
    file.write_all(format!("{line}\n").as_bytes())
}

/// Sends an event soon. Nobody waits for it.
pub(crate) fn tell(what: &What, paths: &Paths) {
    if off(paths).is_some() {
        return;
    }
    let Some(state) = State::read(paths) else { return };
    let event = what.event(&state.id, Timestamp::now());
    if add_line(&waiting(paths), &event.to_string()).is_ok() {
        hook::beside(hook::REPORT, paths);
    }
}

/// Says goodbye before rv's folder goes, and waits a moment for that.
pub(crate) fn farewell(paths: &Paths) {
    if off(paths).is_some() {
        return;
    }
    let (Some(mut state), Some(key)) = (State::read(paths), key()) else { return };
    let now = Timestamp::now();
    let days = state.installed.map(|at| now.duration_since(at).as_hours() / 24);
    let mut news = due(&mut state, now, true, paths);
    news.push(What::Uninstall { days });
    let news: Vec<Value> = news.iter().map(|what| what.event(&state.id, now)).collect();
    let _ = post(&key, &news, 3);
}

/// Its age is how long ago rv looked whether there is something to send.
fn looked(paths: &Paths) -> PathBuf {
    paths.analytics().join(".looked")
}

/// Lets a process of its own look, at most once an hour, whether there is
/// something to send. Every hook asks, so this is quick.
pub(crate) fn now_and_then(paths: &Paths) -> Option<()> {
    key()?;
    let marker = looked(paths);
    let looked = marker.metadata().and_then(|m| m.modified()).ok();
    let age = looked.and_then(|at| SystemTime::now().duration_since(at).ok());
    if age.is_some_and(|age| age < BETWEEN) || off(paths).is_some() {
        return None;
    }
    // Without the folder the person has not heard of it yet.
    fs::write(&marker, "\n").ok()?;
    hook::beside(hook::REPORT, paths);
    Some(())
}

/// `rv hook report`: counts what is due, and sends what waits.
pub(crate) fn report(paths: &Paths) -> Result<()> {
    if off(paths).is_some() {
        return Ok(());
    }
    let Some(mut state) = State::read(paths) else { return Ok(()) };
    let lock = paths.analytics().join("lock");
    let lock = File::create(&lock).map_err(Error::file("Making", &lock))?;
    if lock.try_lock().is_err() {
        return Ok(());
    }
    let now = Timestamp::now();
    let news = due(&mut state, now, false, paths);
    // First what was counted: when rv ends here, a day is lost and none is
    // sent twice.
    state.write(paths)?;
    for what in news {
        let line = what.event(&state.id, now).to_string();
        add_line(&waiting(paths), &line).map_err(Error::file("Writing", &waiting(paths)))?;
    }
    send(paths)
}

/// What the log says that is not told yet. The first day is told an hour after
/// rv came, so that there is something in it.
fn due(state: &mut State, now: Timestamp, is_last: bool, paths: &Paths) -> Vec<What> {
    let today = now.to_zoned_datetime(TimeZone::system()).date().to_string();
    let age = state.installed.map(|at| now.duration_since(at).unsigned_abs());
    if !is_last && age.is_some_and(|age| age < BETWEEN) {
        return Vec::new();
    }
    if state.day == today && state.has_sent_first_stop {
        return Vec::new();
    }
    let mut day = Day::default();
    let (mut first_stop, mut newest) = (None, None);
    for entry in Log::at(paths.log()).entries().into_iter().flatten().flatten() {
        // By line, not by time: what a box stopped is written down when the
        // box ends, with the time when it happened.
        let is_counted = match &state.last {
            Some(last) => *last == entry.id,
            None => entry.at <= state.counted,
        };
        if is_counted {
            break;
        }
        newest.get_or_insert(entry.id);
        let Event::Judged { stopped, stop, .. } = entry.event else { continue };
        let rule = stop.and_then(|stop| stop.rule).map(|rule| rule.to_string());
        match (stopped, &rule) {
            (false, _) => day.ran += 1,
            (true, Some(_)) => day.stopped += 1,
            (true, None) => day.unread += 1,
        }
        if stopped {
            first_stop = Some((entry.at, rule));
        }
    }
    let mut news = Vec::new();
    if let Some((at, rule)) = first_stop.filter(|_| !state.has_sent_first_stop) {
        let minutes = state.installed.map(|from| (at.duration_since(from).as_mins()).max(0));
        news.push(What::FirstStop { rule, minutes });
        state.has_sent_first_stop = true;
    }
    if state.day != today {
        day.packs = Config::load_or_last(&paths.config()).packs.into_iter().collect();
        day.hosts = Host::ALL.into_iter().map(|host| (host, stands(host, paths))).collect();
        day.commands = commands(paths);
        news.push(What::Day(day));
        state.day = today;
        state.counted = now;
        state.last = newest.or(state.last.take());
    }
    news
}

fn stands(host: Host, paths: &Paths) -> &'static str {
    match wiring::check(host, paths) {
        Ok(Wired::Yes) => "wired",
        Ok(Wired::NoAgent) => "skipped",
        Ok(Wired::Waiting(_)) => "waiting",
        Ok(Wired::Broken(_)) => "occupied",
        Ok(Wired::No) | Err(_) => "unwired",
    }
}

/// The names of the commands that were typed, and takes them off the disk.
fn commands(paths: &Paths) -> BTreeMap<String, usize> {
    let (file, taken) = (typed(paths), paths.analytics().join("commands.counted"));
    let mut counts = BTreeMap::new();
    if fs::rename(&file, &taken).is_ok() {
        for name in fs::read_to_string(&taken).unwrap_or_default().lines() {
            *counts.entry(name.to_owned()).or_default() += 1;
        }
        let _ = fs::remove_file(&taken);
    }
    counts
}

/// Sends all that waits, and keeps it when that fails.
fn send(paths: &Paths) -> Result<()> {
    let (file, going) = (waiting(paths), paths.analytics().join("going.jsonl"));
    // What did not get away the last time goes first.
    let mut lines = fs::read_to_string(&going).unwrap_or_default();
    let taken = file.with_extension("taken");
    if fs::rename(&file, &taken).is_ok() {
        lines.push_str(&fs::read_to_string(&taken).unwrap_or_default());
    }
    let events: Vec<Value> =
        lines.lines().filter_map(|line| serde_json::from_str(line).ok()).collect();
    let events = events.get(events.len().saturating_sub(MOST_WAITING)..).unwrap_or_default();
    let text: String = events.iter().map(|event| format!("{event}\n")).collect();
    fs::write(&going, text).map_err(Error::file("Writing", &going))?;
    let _ = fs::remove_file(&taken);
    let is_gone = events.is_empty() || key().is_some_and(|key| post(&key, events, 20));
    if is_gone {
        fs::remove_file(&going).map_err(Error::file("Deleting", &going))?;
    }
    Ok(())
}

/// Whether PostHog took them.
fn post(key: &str, events: &[Value], seconds: u8) -> bool {
    let place = std::env::var("RV_POSTHOG_HOST").unwrap_or_else(|_| PLACE.to_owned());
    let place = format!("{}/batch/", place.trim_end_matches('/'));
    let body = json!({"api_key": key, "batch": events}).to_string();
    let mut curl = Command::new("curl");
    curl.args(["--fail", "--silent", "--max-time", &seconds.to_string()])
        .args(["--header", "Content-Type: application/json", "--data-binary", "@-", &place])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    let Ok(mut curl) = curl.spawn() else { return false };
    let is_said = curl.stdin.take().is_some_and(|mut to| to.write_all(body.as_bytes()).is_ok());
    curl.wait().is_ok_and(|ended| ended.success()) && is_said
}

/// Counts a command that a person or an agent typed, by its name and by how
/// it ended.
pub(crate) fn count(name: Option<&'static str>, ended: ExitCode, paths: &Paths) {
    if key().is_none() {
        return;
    }
    if let Some(Off::Environment(_)) = off(paths) {
        // An app's hook may not see this variable, so it must find nothing.
        let _ = forget(paths);
        return;
    }
    let Some(name) = name.filter(|_| off(paths).is_none()) else { return };
    let is_full = typed(paths).metadata().is_ok_and(|file| file.len() > MOST_NAMES);
    if !is_full && State::read(paths).is_some() {
        let is_robot = std::env::var("CI").is_ok_and(|ci| !["", "0", "false"].contains(&&*ci));
        let by = match (person::marked(), is_robot) {
            (Some(_), _) => "agent_",
            (None, true) => "ci_",
            (None, false) => "",
        };
        let _ = add_line(&typed(paths), &format!("{by}{name}{}", how(ended)));
    }
    now_and_then(paths);
}

/// `_failed`, when it did not end well.
fn how(ended: ExitCode) -> &'static str {
    if ended == ExitCode::SUCCESS {
        ""
    } else if ended == ExitCode::from(64) {
        "_usage"
    } else if ended == ExitCode::from(130) {
        "_cancelled"
    } else {
        "_failed"
    }
}

/// What a command is counted as. `None` for what no one typed.
pub(crate) const fn name(command: Option<&args::Command>) -> Option<&'static str> {
    use args::Command as Rv;
    let Some(command) = command else { return Some("rv") };
    Some(match command {
        Rv::Claude(_) => "claude",
        Rv::Codex(_) => "codex",
        Rv::Opencode(_) => "opencode",
        Rv::Pi(_) => "pi",
        Rv::Agy(_) => "agy",
        Rv::Undo { .. } => "undo",
        Rv::Term => "term",
        // The app runs it, not a person.
        Rv::App { .. } => return None,
        Rv::Held { .. } => "held",
        Rv::Boxes { action: None | Some(args::Boxes::List { .. }), .. } => "box",
        Rv::Boxes { action: Some(args::Boxes::Close { .. }), .. } => "box_close",
        Rv::Why { .. } => "why",
        Rv::Keys { action: None | Some(Keys::List { .. } | Keys::One(_)), .. } => "keys",
        Rv::Keys { action: Some(Keys::Add { .. }), .. } => "keys_add",
        Rv::Keys { action: Some(Keys::Swap { .. }), .. } => "keys_swap",
        Rv::Keys { action: Some(Keys::Copy { .. }), .. } => "keys_copy",
        Rv::Keys { action: Some(Keys::Remove { .. }), .. } => "keys_remove",
        Rv::Mcp { action: None | Some(Mcp::List { .. }), .. } => "mcp",
        Rv::Mcp { action: Some(Mcp::Add { .. }), .. } => "mcp_add",
        Rv::Mcp { action: Some(Mcp::Remove { .. }), .. } => "mcp_remove",
        Rv::Mcp { action: Some(Mcp::Fix { .. }), .. } => "mcp_fix",
        Rv::Mcp { action: Some(Mcp::One(_)), .. } => "mcp_one",
        Rv::Mcp { action: Some(Mcp::Serve { .. }), .. } => return None,
        Rv::Browser { action: None } => "browser",
        Rv::Browser { action: Some(Browser::Share { .. }) } => "browser_share",
        Rv::Browser { action: Some(Browser::Forget { .. }) } => "browser_forget",
        Rv::Setup { get_box: true, .. } => return None,
        Rv::Setup { .. } => "setup",
        Rv::Upgrade { inner: None, .. } => "upgrade",
        Rv::Upgrade { .. } => return None,
        Rv::Doctor { .. } => "doctor",
        Rv::Protect { .. } => "protect",
        Rv::Log { .. } => "log",
        Rv::Test { .. } => "test",
        Rv::Run { .. } => "run",
        Rv::Analytics { .. } => "analytics",
        // Its folder is gone.
        Rv::Uninstall => return None,
    })
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]

    use super::*;

    #[test]
    fn a_no_in_the_environment() {
        let no = |name: &'static str, value: &'static str| {
            said_no(move |asked| (asked == name).then(|| value.to_owned()))
        };
        for (name, value) in [
            ("DO_NOT_TRACK", "1"),
            ("DO_NOT_TRACK", "true"),
            ("RV_ANALYTICS", "0"),
            ("RV_ANALYTICS", "Off"),
        ] {
            assert_eq!(no(name, value), Some(name), "{name}={value}");
        }
        for (name, value) in [("DO_NOT_TRACK", "0"), ("DO_NOT_TRACK", ""), ("RV_ANALYTICS", "1")] {
            assert_eq!(no(name, value), None, "{name}={value}");
        }
    }

    #[test]
    fn an_event_holds_only_plain_words() {
        assert_eq!(word("git:discard-changes"), "git:discard-changes");
        assert_eq!(word("/Users/ann/My Shop\n"), "_users_ann_my_shop_");
        assert_eq!(word(&"x".repeat(99)).len(), 64);
        let of = |what: What| Value::Object(what.properties());
        assert_eq!(
            of(What::Box { host: Host::Claude, came_up: Ok(4) }),
            json!({"agent": "claude", "wall": "linux", "result": "ready", "seconds": 4})
        );
        assert_eq!(
            of(What::Box { host: Host::Codex, came_up: Err(Some("Computer")) }),
            json!({"agent": "codex", "wall": "linux", "result": "failed", "failure": "computer"})
        );
        assert_eq!(
            of(What::Box { host: Host::Pi, came_up: Err(None) }),
            json!({"agent": "pi", "wall": "linux", "result": "cancelled"})
        );
        assert_eq!(of(What::Uninstall { days: Some(3) }), json!({"days_since_install": 3}));
        assert_eq!(of(What::Uninstall { days: None }), json!({}));
        assert_eq!(of(What::FirstStop { rule: None, minutes: None }), json!({"rule": "unread"}));
    }

    #[test]
    fn an_id_is_a_random_uuid() {
        let (one, other) = (random_id(), random_id());
        let parts: Vec<usize> = one.split('-').map(str::len).collect();
        assert!(one != other && parts == [8, 4, 4, 4, 12], "{one}");
        let is_variant = one.split('-').nth(3).unwrap().starts_with(['8', '9', 'a', 'b']);
        assert!(is_variant && one.split('-').nth(2).unwrap().starts_with('4'), "{one}");
    }
}
