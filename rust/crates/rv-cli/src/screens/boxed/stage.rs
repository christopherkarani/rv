//! The rows of a start and of an end: one for each step, with a spinner while
//! it runs and what it found when it is done. When all is well they fold into
//! one line.
//!
//! Everything goes to standard error, so that an agent's output can be
//! piped. Without a terminal there is nothing live, only the lines.

use std::io::{IsTerminal as _, Write as _};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use anstyle::{AnsiColor, Style};
use console::{Term, measure_text_width, strip_ansi_codes, truncate_str};

use crate::look::{GREY, Mark};

const CYAN: Style = AnsiColor::Cyan.on_default();
const FRAMES: [char; 10] = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'];
const BETWEEN_FRAMES: Duration = Duration::from_millis(80);
/// How long a step stays on the screen at least, so that it can be read.
const LEAST: Duration = Duration::from_millis(450);
/// How long the finished rows stay before they fold.
const BEFORE_FOLD: Duration = Duration::from_millis(500);
/// Below this many columns, times go behind the text.
const WIDE: usize = 70;
const SLOW: Duration = Duration::from_secs(8);
const BETWEEN_TIPS: Duration = Duration::from_millis(2200);
/// No tips for a wait that is over at once.
const BEFORE_TIPS: Duration = Duration::from_millis(1500);

pub(in crate::screens) struct Stage {
    state: Arc<Mutex<State>>,
    painter: Option<std::thread::JoinHandle<()>>,
}

#[derive(Default)]
struct State {
    is_live: bool,
    has_colour: bool,
    /// Running steps, the oldest first.
    rows: Vec<Row>,
    /// How many of its lines are on the screen, below everything else.
    painted: usize,
    /// Lines above them that [`Stage::fold`] takes away.
    foldable: usize,
    tips: Vec<String>,
    /// Steps do not show themselves: one row stands for all.
    is_brief: bool,
    made: usize,
    is_over: bool,
}

struct Row {
    id: usize,
    /// Without one, the row shows how long it has been.
    label: &'static str,
    doing: String,
    beside: String,
    under: String,
    /// What to say when it takes long.
    slow: &'static str,
    since: Instant,
}

/// One running step. Dropped without a word, its row goes away.
pub(in crate::screens) struct Step {
    state: Arc<Mutex<State>>,
    id: Option<usize>,
    label: &'static str,
    since: Instant,
}

impl Stage {
    pub(in crate::screens) fn new() -> Self {
        let stderr = std::io::stderr();
        let has_colour = anstream::AutoStream::choice(&stderr) != anstream::ColorChoice::Never;
        let is_live =
            stderr.is_terminal() && std::env::var_os("TERM").is_none_or(|term| term != "dumb");
        let state = Arc::new(Mutex::new(State { is_live, has_colour, ..Default::default() }));
        let painter = is_live.then(|| {
            let state = Arc::clone(&state);
            std::thread::spawn(move || {
                loop {
                    std::thread::sleep(BETWEEN_FRAMES);
                    let mut state = lock(&state);
                    if state.is_over {
                        return;
                    }
                    state.paint(&[]);
                }
            })
        });
        Self { state, painter }
    }

    /// `◆ rv claude  ~/shop              first start on this Mac`
    pub(super) fn header(&self, what: &str, place: &str, note: &str) {
        let bold = crate::look::BOLD;
        let left = format!("{bold}◆ rv {what}{bold:#}  {GREY}{place}{GREY:#}");
        lock(&self.state).print(&[beside(&left, note, false)]);
    }

    pub(super) fn is_live(&self) -> bool {
        lock(&self.state).is_live
    }

    /// From here on only what [`Stage::always`] starts is shown.
    pub(super) fn be_brief(&self) {
        lock(&self.state).is_brief = true;
    }

    /// Starts a step: `⠋ Folder    packing shop for its box`
    pub(super) fn step(&self, label: &'static str, doing: &str) -> Step {
        let is_shown = !lock(&self.state).is_brief;
        self.start(label, doing, is_shown)
    }

    /// Starts a step of an end: `⠋ Stopping the box      0.4s`, and then
    /// `✓ Stopped   …`.
    pub(in crate::screens) fn act(&self, label: &'static str, doing: &str) -> Step {
        let mut step = self.start("", doing, true);
        step.label = label;
        step
    }

    /// In a brief start, the one row that stands for all steps.
    pub(super) fn whole(&self, label: &'static str, doing: &str) -> Option<Step> {
        let is_brief = lock(&self.state).is_brief;
        is_brief.then(|| self.start(label, doing, true))
    }

    fn start(&self, label: &'static str, doing: &str, is_shown: bool) -> Step {
        let mut state = lock(&self.state);
        let since = Instant::now();
        state.made += 1;
        let id = is_shown.then_some(state.made);
        if let Some(id) = id {
            let row = Row {
                id,
                label,
                doing: doing.to_owned(),
                beside: String::new(),
                under: String::new(),
                slow: "",
                since,
            };
            state.rows.push(row);
            state.paint(&[]);
        }
        Step { state: Arc::clone(&self.state), id, label, since }
    }

    /// True things to read during a long wait.
    pub(super) fn tips(&self, tips: Vec<String>) {
        lock(&self.state).tips = tips;
    }

    /// Lines that stay.
    pub(super) fn print(&self, lines: &[String]) {
        lock(&self.state).print(lines);
    }

    /// Puts these lines in the place of the finished rows, when there is a
    /// terminal to do that in. A pipe has the rows and gets the lines too.
    pub(super) fn fold(&self, lines: &[String]) {
        let can_fold = {
            let state = lock(&self.state);
            state.is_live && state.foldable > 0
        };
        if can_fold {
            std::thread::sleep(BEFORE_FOLD);
        }
        let mut state = lock(&self.state);
        let height = Term::stderr().size_checked().map_or(0, |(height, _)| usize::from(height));
        if can_fold && state.foldable + state.painted < height {
            state.painted += state.foldable;
        }
        state.foldable = 0;
        state.print(lines);
    }

    /// So many lines were written below the rows by somebody else, and fold
    /// with them.
    pub(super) fn wrote(&self, lines: usize) {
        lock(&self.state).foldable += lines;
    }

    /// The finished rows stay as they are.
    pub(super) fn keep_rows(&self) {
        lock(&self.state).foldable = 0;
    }

    /// Runs something that asks on the terminal by itself. No row moves
    /// meanwhile.
    pub(in crate::screens) fn hold<T>(&self, ask: impl FnOnce() -> T) -> T {
        let mut state = lock(&self.state);
        let rows = std::mem::take(&mut state.rows);
        state.paint(&[]);
        let answer = ask();
        state.rows = rows;
        answer
    }

    /// Nothing moves any more: somebody else has the terminal.
    pub(super) fn rest(&mut self) {
        {
            let mut state = lock(&self.state);
            state.rows.clear();
            state.paint(&[]);
            state.is_over = true;
        }
        if let Some(painter) = self.painter.take() {
            let _ = painter.join();
        }
    }
}

impl Drop for Stage {
    fn drop(&mut self) {
        self.rest();
    }
}

impl Step {
    fn change(&self, change: impl FnOnce(&mut Row)) {
        let mut state = lock(&self.state);
        if let Some(row) = state.rows.iter_mut().find(|row| Some(row.id) == self.id) {
            change(row);
        }
    }

    pub(in crate::screens) fn doing(&self, text: &str) {
        self.change(|row| text.clone_into(&mut row.doing));
    }

    /// A second line for when the step waits on something outside rv.
    pub(in crate::screens) fn when_slow(&self, text: &'static str) {
        self.change(|row| row.slow = text);
    }

    /// `━━━━━━━━──── 412 of 1,013 MB          1.2 MB/s`
    pub(super) fn bar(&self, arrived: &Arrived) {
        let width = if columns() < WIDE { 14 } else { 26 };
        self.change(|row| {
            row.doing = format!("{} {}", bar(arrived.share(), width), arrived.of());
            row.beside = arrived.speed();
            row.under = arrived.left();
        });
    }

    /// The step is done: `✓ Folder    shop · 412 files                1.2s`
    pub(in crate::screens) fn done(self, found: &str) {
        let Some(id) = self.id else { return };
        let took = self.since.elapsed();
        if let Some(rest) = LEAST.checked_sub(took).filter(|_| lock(&self.state).is_live) {
            std::thread::sleep(rest);
        }
        let mut state = lock(&self.state);
        state.rows.retain(|row| row.id != id);
        state.print(&[line(Mark::Done, self.label, found, &short(took))]);
        state.foldable += 1;
    }
}

impl Drop for Step {
    fn drop(&mut self) {
        let mut state = lock(&self.state);
        state.rows.retain(|row| Some(row.id) != self.id);
        state.paint(&[]);
    }
}

fn lock(state: &Mutex<State>) -> MutexGuard<'_, State> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

impl State {
    fn print(&mut self, lines: &[String]) {
        self.paint(lines);
    }

    /// Writes the lines in the place of the live rows, and those below again.
    fn paint(&mut self, lines: &[String]) {
        let columns = columns();
        let mut text = String::new();
        if self.painted > 0 {
            text = format!("\x1b[{}A\r\x1b[J", self.painted);
        }
        // The terminal may be in the agent's hands already, where a line
        // break alone does not go back to the left.
        let end = if self.is_live { "\r\n" } else { "\n" };
        let live = self.live();
        for line in lines.iter().chain(&live) {
            let line = if self.is_live { truncate_str(line, columns, "…") } else { line.into() };
            let line =
                if self.has_colour { line } else { strip_ansi_codes(&line).into_owned().into() };
            text.push_str(&line);
            text.push_str(end);
        }
        self.painted = live.len();
        if !text.is_empty() {
            let mut stderr = std::io::stderr().lock();
            let _ = stderr.write_all(text.as_bytes()).and_then(|()| stderr.flush());
        }
    }

    fn live(&self) -> Vec<String> {
        if !self.is_live {
            return Vec::new();
        }
        let mut lines = Vec::new();
        for (at, row) in self.rows.iter().enumerate() {
            let frame = row.since.elapsed().as_millis() / BETWEEN_FRAMES.as_millis();
            let frame = usize::try_from(frame).unwrap_or(0) + at * 3;
            let frame = FRAMES.get(frame % FRAMES.len()).copied().unwrap_or(' ');
            lines.push(if row.label.is_empty() {
                let left = format!("{CYAN}{frame}{CYAN:#} {}", row.doing);
                beside(&left, &short(row.since.elapsed()), true)
            } else {
                let left = format!("{CYAN}{frame}{CYAN:#} {:<9} {}", row.label, row.doing);
                beside(&left, &row.beside, false)
            });
            let is_slow = !row.slow.is_empty() && row.since.elapsed() > SLOW;
            let under = if is_slow { row.slow } else { &row.under };
            if !under.is_empty() {
                lines.push(format!("{:12}{GREY}{under}{GREY:#}", ""));
            }
        }
        let waited = self.rows.first().map_or(Duration::ZERO, |row| row.since.elapsed());
        if let Some(since) = waited.checked_sub(BEFORE_TIPS).filter(|_| !self.tips.is_empty()) {
            let at = since.as_millis() / BETWEEN_TIPS.as_millis();
            let at = usize::try_from(at).unwrap_or(0) % self.tips.len();
            let ahead = if columns() < WIDE { "" } else { "while you wait · " };
            let tip = self.tips.get(at).map_or("", String::as_str);
            lines.extend([String::new(), format!("  {GREY}{ahead}{tip}{GREY:#}")]);
        }
        lines
    }
}

/// `✓ Folder    shop · 412 files                                   1.2s`
pub(super) fn line(mark: Mark, label: &str, text: &str, took: &str) -> String {
    beside(&format!("{mark} {label:<9} {GREY}{text}{GREY:#}"), took, true)
}

/// Puts a short text at the right edge of the window. A narrow one, or none,
/// has it behind the text.
fn beside(left: &str, right: &str, is_time: bool) -> String {
    let columns = columns();
    let taken = measure_text_width(left) + measure_text_width(right);
    if right.is_empty() {
        left.to_owned()
    } else if columns < WIDE || !Term::stderr().is_term() {
        let right = if is_time { format!("[{right}]") } else { format!("· {right}") };
        format!("{left} {GREY}{right}{GREY:#}")
    } else {
        let gap = columns.saturating_sub(taken).max(2);
        format!("{left}{:gap$}{GREY}{right}{GREY:#}", "")
    }
}

fn columns() -> usize {
    Term::stderr().size_checked().map_or(80, |(_, columns)| usize::from(columns))
}

fn bar(share: f64, width: usize) -> String {
    // As many as fit is the point.
    #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss, clippy::cast_precision_loss)]
    let full = (share.clamp(0.0, 1.0) * width as f64).round() as usize;
    let (full, rest) = ("━".repeat(full), "─".repeat(width - full));
    format!("{CYAN}{full}{CYAN:#}{GREY}{rest}{GREY:#}")
}

/// How much of a download is here.
#[derive(Debug, Clone)]
pub(super) struct Arrived {
    since: Instant,
    /// What an earlier start got already.
    before: Option<u64>,
    now: u64,
    all: u64,
}

impl Arrived {
    pub(super) fn new() -> Self {
        Self { since: Instant::now(), before: None, now: 0, all: 0 }
    }

    pub(super) fn now(&mut self, now: u64, all: u64) {
        self.before.get_or_insert(now);
        (self.now, self.all) = (now, all);
    }

    /// `412 of 1,013 MB`
    pub(super) fn of(&self) -> String {
        format!("{} of {} MB", megabytes(self.now), megabytes(self.all))
    }

    #[allow(clippy::cast_precision_loss)]
    fn share(&self) -> f64 {
        if self.all == 0 { 0.0 } else { self.now as f64 / self.all as f64 }
    }

    /// Bytes a second, once that can be told.
    #[allow(clippy::cast_precision_loss)]
    fn rate(&self) -> Option<f64> {
        let took = self.since.elapsed().as_secs_f64();
        let new = self.now.saturating_sub(self.before.unwrap_or(0));
        (took > 1.0 && new > 0).then_some(new as f64 / took)
    }

    fn speed(&self) -> String {
        self.rate().map_or(String::new(), |rate| format!("{:.1} MB/s", rate / 1e6))
    }

    #[allow(clippy::cast_precision_loss)]
    fn left(&self) -> String {
        let Some(rate) = self.rate() else { return String::new() };
        let minutes = self.all.saturating_sub(self.now) as f64 / rate / 60.0;
        match minutes {
            ..1.0 => "less than a minute left".to_owned(),
            _ => format!("about {minutes:.0} min left"),
        }
    }
}

pub(super) fn megabytes(bytes: u64) -> String {
    let number = usize::try_from(bytes / 1_000_000).unwrap_or(usize::MAX);
    crate::look::count(number, "", "").trim_end().to_owned()
}

/// `0.3s`, `14m 31s`
pub(super) fn short(took: Duration) -> String {
    match took.as_secs() {
        ..60 => format!("{:.1}s", took.as_secs_f64()),
        all @ 60..3600 => format!("{}m {:02}s", all / 60, all % 60),
        all => format!("{}h {:02}m", all / 3600, all / 60 % 60),
    }
}

/// `18 min`
pub(super) fn long(took: Duration) -> String {
    match took.as_secs() {
        all @ ..60 => format!("{} s", all.max(1)),
        all @ 60..3600 => format!("{} min", all / 60),
        all => format!("{} h {} min", all / 3600, all / 60 % 60),
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::*;

    #[test]
    fn times_and_sizes() {
        assert_eq!(short(Duration::from_millis(320)), "0.3s");
        assert_eq!(short(Duration::from_secs(871)), "14m 31s");
        assert_eq!(short(Duration::from_secs(3720)), "1h 02m");
        assert_eq!(long(Duration::from_secs(59)), "59 s");
        assert_eq!(long(Duration::from_secs(1100)), "18 min");
        assert_eq!(long(Duration::from_secs(8000)), "2 h 13 min");
        assert_eq!(megabytes(1_013_400_000), "1,013");
    }

    #[test]
    fn a_download_that_goes_on_counts_only_what_is_new() {
        let mut arrived = Arrived::new();
        arrived.since = Instant::now().checked_sub(Duration::from_secs(10)).unwrap();
        arrived.now(400_000_000, 1_000_000_000);
        assert_eq!((arrived.speed(), arrived.left()), (String::new(), String::new()));
        arrived.now(412_000_000, 1_000_000_000);
        assert_eq!(arrived.of(), "412 of 1,000 MB");
        assert_eq!(arrived.speed(), "1.2 MB/s");
        assert_eq!(arrived.left(), "about 8 min left");
        assert_eq!(strip_ansi_codes(&bar(0.5, 4)), "━━──");
    }

    #[test]
    fn a_pipe_gets_plain_lines() {
        let row = line(Mark::Done, "Folder", "shop · 412 files", "1.2s");
        assert_eq!(strip_ansi_codes(&row), "✓ Folder    shop · 412 files [1.2s]");
    }
}
