//! The rows of a start and of an end: one for each step, with a spinner while
//! it runs and what it found when it is done. When all is well they fold into
//! one line.
//!
//! Beside an agent everything goes to standard error, so that its output can
//! be piped. Without a terminal there is nothing live, only the lines.

use std::io::IsTerminal as _;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use console::{Term, truncate_str};

use super::paint::{Surface, TEXT, beside, columns, finish_within, margin, surface};
use super::{LABEL, Mark, blue, bold, grey, pad, paint::shine};

const FRAMES: [char; 10] = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏'];
pub(super) const BETWEEN_FRAMES: Duration = Duration::from_millis(80);
/// How long a step stays on the screen at least, so that it can be read.
const LEAST: Duration = Duration::from_millis(450);
/// How far apart the moments are that a download's speed is told from.
const BETWEEN_MARKS: Duration = Duration::from_secs(8);
/// Where the text starts behind a label in setup's sections.
const SECTION: usize = 16;
/// How long the finished rows stay before they fold.
const BEFORE_FOLD: Duration = Duration::from_millis(500);
/// Nobody waited for less.
const WORTH_A_TIME: Duration = Duration::from_millis(200);
/// A step that runs for so long shows for how long.
const WAITS: Duration = Duration::from_secs(2);
/// In a narrower window a download's bar is short.
const WIDE: usize = 70;
const SLOW: Duration = Duration::from_secs(8);

pub(crate) struct Stage {
    state: Arc<Mutex<State>>,
    painter: Option<std::thread::JoinHandle<()>>,
}

#[derive(Default)]
struct State {
    /// On standard error.
    is_beside: bool,
    is_live: bool,
    surface: Option<Surface>,
    /// Running steps, the oldest first.
    rows: Vec<Row>,
    /// How many of its lines are on the screen, below everything else.
    painted: usize,
    /// Lines above them that [`Stage::fold`] takes away.
    foldable: usize,
    /// All steps share one line: what happens now. It becomes the last one.
    is_one: bool,
    /// The step that just ended, until another one takes the line.
    lingers: Option<Row>,
    /// When the first step began.
    began: Option<Instant>,
    /// Steps do not show themselves: one row stands for all.
    is_brief: bool,
    /// How long the longest label is, when one is longer than usual.
    label: usize,
    /// Times stand in brackets behind the text: `✓ Found  Claude  [0.1s]`.
    in_brackets: bool,
    made: usize,
    is_over: bool,
}

struct Row {
    id: usize,
    label: &'static str,
    doing: String,
    /// A download shows how far it is.
    arrived: Option<Arrived>,
    /// How far it is otherwise, asked for each time the row is drawn.
    count: Option<Box<dyn Fn() -> String + Send>>,
    /// Lines below it, for as long as it runs.
    more: Vec<String>,
    /// What to say when it takes long.
    slow: String,
    since: Instant,
}

/// One running step. Dropped without a word, its row goes away.
pub(crate) struct Step {
    state: Arc<Mutex<State>>,
    id: Option<usize>,
    label: &'static str,
    since: Instant,
}

impl Stage {
    /// The steps of a screen.
    pub(crate) fn new() -> Self {
        let out = std::io::stdout();
        Self::with(false, out.is_terminal(), surface(&out))
    }

    /// No step shows itself: a program reads the answer.
    pub(crate) fn silent() -> Self {
        let stage = Self::with(false, false, Surface::Pipe);
        stage.be_brief();
        stage
    }

    /// The steps around an agent, which has the output.
    pub(crate) fn beside() -> Self {
        let out = std::io::stderr();
        Self::with(true, out.is_terminal(), surface(&out))
    }

    fn with(is_beside: bool, is_terminal: bool, surface: Surface) -> Self {
        let is_live = is_terminal && std::env::var_os("TERM").is_none_or(|term| term != "dumb");
        let surface = Some(surface);
        let state = State { is_beside, is_live, surface, ..Default::default() };
        let state = Arc::new(Mutex::new(state));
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

    /// The steps of a section: labels as wide as setup's, and each time in
    /// brackets behind the text.
    pub(crate) fn in_sections(&self) {
        let mut state = lock(&self.state);
        state.label = SECTION;
        state.in_brackets = true;
    }

    /// A line in the steps' own shape, for something that was no step.
    pub(crate) fn tell(&self, mark: Mark, label: &str, text: &str, took: Option<Duration>) {
        let mut state = lock(&self.state);
        let line = state.told(mark, label, text, took);
        let lines = state.print(&[line]);
        state.foldable += lines;
    }

    /// The window's title, while there is something to tell there.
    pub(crate) fn title(&self, text: &str) {
        let state = lock(&self.state);
        if state.is_live {
            let text = super::plain(text);
            state.write(&format!("\x1b]0;{text}\x07"));
        }
    }

    pub(crate) fn is_live(&self) -> bool {
        lock(&self.state).is_live
    }

    /// From here on only what [`Stage::always`] starts is shown.
    pub(crate) fn be_brief(&self) {
        lock(&self.state).is_brief = true;
    }

    /// The steps take turns in one line, which [`Self::fold`] turns into what
    /// came of them all. A pipe gets each one, as ever.
    pub(crate) fn in_one_line(&self) {
        let mut state = lock(&self.state);
        state.is_one = state.is_live;
    }

    /// Starts a step: `⠋ Copying shop`, and then `✓ Folder    shop · 9 files`.
    pub(crate) fn step(&self, label: &'static str, doing: &str) -> Step {
        let is_shown = !lock(&self.state).is_brief;
        self.start(label, doing, is_shown)
    }

    /// Starts a step that a brief start shows too.
    pub(crate) fn act(&self, label: &'static str, doing: &str) -> Step {
        self.start(label, doing, true)
    }

    /// In a brief start, the one row that stands for all steps.
    pub(crate) fn whole(&self, label: &'static str, doing: &str) -> Option<Step> {
        let is_brief = lock(&self.state).is_brief;
        is_brief.then(|| self.start(label, doing, true))
    }

    fn start(&self, label: &'static str, doing: &str, is_shown: bool) -> Step {
        let mut state = lock(&self.state);
        let since = Instant::now();
        state.began.get_or_insert(since);
        state.made += 1;
        let id = is_shown.then_some(state.made);
        if let Some(id) = id {
            let row = Row {
                id,
                label,
                doing: doing.to_owned(),
                arrived: None,
                count: None,
                more: Vec::new(),
                slow: String::new(),
                since,
            };
            state.rows.push(row);
            state.lingers = None;
            state.paint(&[]);
        }
        Step { state: Arc::clone(&self.state), id, label, since }
    }

    /// Lines that stay.
    pub(crate) fn print(&self, lines: &[String]) {
        let mut state = lock(&self.state);
        state.lingers = None;
        state.print(lines);
    }

    /// Puts these lines in the place of the finished rows, when there is a
    /// terminal to do that in. A pipe has the rows and gets the lines too.
    pub(crate) fn fold(&self, lines: &[String]) {
        let can_fold = {
            let state = lock(&self.state);
            state.is_live && state.foldable > 0
        };
        if can_fold {
            std::thread::sleep(BEFORE_FOLD);
        }
        let mut state = lock(&self.state);
        let height = state.term().size_checked().map_or(0, |(height, _)| usize::from(height));
        if can_fold && state.foldable + state.painted < height {
            state.painted += state.foldable;
        }
        state.foldable = 0;
        state.lingers = None;
        state.print(lines);
    }

    /// The finished rows stay as they are.
    pub(crate) fn keep_rows(&self) {
        lock(&self.state).foldable = 0;
    }

    /// Runs something that asks on the terminal by itself. No row moves
    /// meanwhile. `lines` is how many it leaves on the screen.
    pub(crate) fn hold<T>(&self, lines: usize, ask: impl FnOnce() -> T) -> T {
        let mut state = lock(&self.state);
        let rows = std::mem::take(&mut state.rows);
        state.lingers = None;
        state.paint(&[]);
        let answer = ask();
        state.rows = rows;
        state.foldable += lines;
        answer
    }

    /// Nothing moves any more: somebody else has the terminal.
    pub(crate) fn rest(&mut self) {
        {
            let mut state = lock(&self.state);
            state.rows.clear();
            state.lingers = None;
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

    pub(crate) fn doing(&self, text: &str) {
        self.change(|row| text.clone_into(&mut row.doing));
    }

    /// A second line for when the step waits on something outside rv.
    pub(crate) fn when_slow(&self, text: &str) {
        self.change(|row| text.clone_into(&mut row.slow));
    }

    /// `412 of 1,204 files`, behind what the step does. It is asked for with
    /// every frame.
    pub(crate) fn counts(&self, count: impl Fn() -> String + Send + 'static) {
        self.change(|row| row.count = Some(Box::new(count)));
    }

    /// What a person does meanwhile, below the row.
    pub(crate) fn more(&self, lines: &[&str]) {
        self.change(|row| row.more = lines.iter().map(|line| (*line).to_owned()).collect());
    }

    /// `━━━━━━━━──── 412 of 1,013 MB          1.2 MB/s`
    pub(crate) fn bar(&self, arrived: &Arrived) {
        self.change(|row| row.arrived = Some(arrived.clone()));
    }

    /// The step is done: `✓ Folder    shop · 412 files                1.2s`
    pub(crate) fn done(self, found: &str) {
        self.became(Mark::Done, found);
    }

    /// The step ended in some other way.
    pub(crate) fn became(self, mark: Mark, found: &str) {
        let Some(id) = self.id else { return };
        let took = self.since.elapsed();
        self.rest();
        let mut state = lock(&self.state);
        state.end(id);
        if state.is_one && matches!(mark, Mark::Done) {
            return;
        }
        state.lingers = None;
        let line = if state.in_brackets {
            state.told(mark, self.label, found, (took >= WORTH_A_TIME).then_some(took))
        } else {
            let time = if took < WORTH_A_TIME { String::new() } else { short(took) };
            let label = if state.label > LABEL {
                pad(self.label, state.label)
            } else {
                self.label.to_owned()
            };
            line(mark, &label, found, &time)
        };
        let lines = state.print(&[line]);
        state.foldable += lines;
    }

    /// The step is done and has nothing to tell by itself. It goes away once
    /// it could be read.
    pub(crate) fn shown(self) {
        self.rest();
    }

    /// Waits until the row was there for long enough.
    fn rest(&self) {
        if self.id.is_some()
            && let Some(rest) = LEAST.checked_sub(self.since.elapsed())
            && lock(&self.state).is_live
        {
            std::thread::sleep(rest);
        }
    }
}

impl Drop for Step {
    fn drop(&mut self) {
        let Some(id) = self.id else { return };
        let mut state = lock(&self.state);
        state.end(id);
        state.paint(&[]);
    }
}

fn lock(state: &Mutex<State>) -> MutexGuard<'_, State> {
    state.lock().unwrap_or_else(PoisonError::into_inner)
}

impl State {
    /// `✓ Test stop       stopped before it ran  [41ms]`
    fn told(&self, mark: Mark, label: &str, text: &str, took: Option<Duration>) -> String {
        let label = pad(label, self.label.max(LABEL));
        let time = took.map(|took| format!("  {}", grey(&format!("[{}]", brief(took)))));
        format!("{mark} {}{TEXT}{text}{}", bold(&label), time.unwrap_or_default())
    }

    /// The step's row goes. In one line it stays until the next one comes, or
    /// what stands below would jump.
    fn end(&mut self, id: usize) {
        let Some(at) = self.rows.iter().position(|row| row.id == id) else { return };
        let row = self.rows.remove(at);
        if self.is_one && self.rows.is_empty() {
            self.lingers = Some(row);
        }
    }

    fn term(&self) -> Term {
        if self.is_beside { Term::stderr() } else { Term::stdout() }
    }

    fn write(&self, text: &str) {
        let write = |mut out: Box<dyn std::io::Write>| {
            let _ = out.write_all(text.as_bytes()).and_then(|()| out.flush());
        };
        if self.is_beside {
            write(Box::new(std::io::stderr().lock()));
        } else {
            write(Box::new(std::io::stdout().lock()));
        }
    }

    fn print(&mut self, lines: &[String]) -> usize {
        self.paint(lines)
    }

    /// Writes the lines in the place of the live rows, and those below again.
    /// How many lines stay.
    fn paint(&mut self, lines: &[String]) -> usize {
        let columns = columns(&self.term());
        let on = self.surface.unwrap_or(Surface::Pipe);
        let mut text = String::new();
        if self.painted > 0 {
            text = format!("\x1b[{}A\r\x1b[J", self.painted);
        }
        // The terminal may be in the agent's hands already, where a line
        // break alone does not go back to the left.
        let end = if self.is_live { "\r\n" } else { "\n" };
        let live = self.live();
        let all = |lines: &[String]| {
            let lines = lines.iter().flat_map(|line| finish_within(line, on, columns));
            lines.collect::<Vec<_>>()
        };
        let (lines, live) = (all(lines), all(&live));
        for line in lines.iter().chain(&live) {
            text.push_str(&if self.is_live {
                truncate_str(line, columns + margin(on).len(), "…")
            } else {
                line.into()
            });
            text.push_str(end);
        }
        self.painted = live.len();
        if !text.is_empty() {
            self.write(&text);
        }
        lines.len()
    }

    fn live(&self) -> Vec<String> {
        if !self.is_live {
            return Vec::new();
        }
        if self.is_one {
            return self.one_line();
        }
        let width = if columns(&self.term()) < WIDE { 12 } else { 24 };
        let mut lines = Vec::new();
        for (at, row) in self.rows.iter().enumerate() {
            let since = row.since.elapsed();
            let ahead = BETWEEN_FRAMES * 3 * u32::try_from(at).unwrap_or(0);
            let turn = bold(&frame(since + ahead).to_string());
            let mut under = String::new();
            if let Some(arrived) = &row.arrived {
                let of = grey(&arrived.of());
                let bar = bar(arrived.share(), width);
                let left = format!("{turn} {}{bar}  {of}", bold(&labelled(row.label)));
                lines.push(beside(&left, &grey(&arrived.speed())));
                under = arrived.left();
            } else {
                let time = if since < WAITS { String::new() } else { short(since) };
                lines.push(beside(&format!("{turn} {}", row.doing(since)), &grey(&time)));
            }
            if let Some(slow) = row.is_slow() {
                slow.clone_into(&mut under);
            }
            if !under.is_empty() {
                lines.push(format!("{:12}{}", "", grey(&under)));
            }
            lines.extend(row.more.iter().map(|line| format!("  {}", grey(line))));
        }
        lines
    }

    /// `⠋ Copying shop  412 of 1,204 files                            2.1s`
    fn one_line(&self) -> Vec<String> {
        // What a person must do comes first, and then the longest wait.
        let rows = || self.rows.iter().rev();
        let row = rows()
            .find(|row| row.is_slow().is_some())
            .or_else(|| rows().find(|row| row.arrived.is_some()))
            .or_else(|| rows().next())
            .or(self.lingers.as_ref());
        let Some(row) = row else { return Vec::new() };
        let since = self.began.unwrap_or(row.since).elapsed();
        let time = if since < WAITS { String::new() } else { short(since) };
        let left = format!("{} {}", bold(&frame(since).to_string()), row.doing(since));
        let mut lines = vec![beside(&left, &grey(&time))];
        if let Some(arrived) = &row.arrived {
            let width = if columns(&self.term()) < WIDE { 16 } else { 40 };
            let bar = bar(arrived.share(), width);
            let left = arrived.left();
            lines.push(format!("  {bar}  {}  {}", grey(&arrived.of()), grey(&left)));
        }
        lines.extend(row.is_slow().map(|slow| format!("  {}", grey(slow))));
        lines
    }
}

impl Row {
    /// What it does, with a light that goes over the words, and how far it is.
    fn doing(&self, since: Duration) -> String {
        let count = self.count.as_ref().map(|count| count()).unwrap_or_default();
        let gap = if count.is_empty() { "" } else { "  " };
        format!("{}{gap}{}", shine(&self.doing, since), grey(&count))
    }

    fn is_slow(&self) -> Option<&str> {
        (!self.slow.is_empty() && self.since.elapsed() > SLOW).then_some(&*self.slow)
    }
}

/// A label up to where the text starts. A longer one pushes the text away.
fn labelled(label: &str) -> String {
    let width = console::measure_text_width(label);
    if width < LABEL {
        pad(label, LABEL)
    } else if label.ends_with(' ') {
        label.to_owned()
    } else {
        format!("{label} ")
    }
}

/// `✓ Folder    shop · 412 files                                   1.2s`
pub(crate) fn line(mark: Mark, label: &str, text: &str, right: &str) -> String {
    let left = format!("{mark} {}{TEXT}{}", bold(&labelled(label)), grey(text));
    if right.is_empty() { left } else { beside(&left, &grey(right)) }
}

/// The same for a sentence that must be read to its end. It goes on below
/// itself when it is long.
pub(crate) fn lines(mark: Mark, label: &str, text: &str) -> Vec<String> {
    let under = " ".repeat(2 + console::measure_text_width(&labelled(label)));
    let room = super::room_beside(under.len());
    let parts = super::fold(text, room);
    let parts: Vec<_> = parts.iter().flat_map(|part| super::at_folders(part, room)).collect();
    let lines = parts.iter().enumerate().map(|(at, part)| match at {
        0 => line(mark, label, part, ""),
        _ => format!("{under}{}", grey(part)),
    });
    lines.collect()
}

/// The spinner after so much time.
pub(super) fn frame(since: Duration) -> char {
    let at = since.as_millis() / BETWEEN_FRAMES.as_millis();
    let at = usize::try_from(at).unwrap_or(0) % FRAMES.len();
    FRAMES.get(at).copied().unwrap_or(' ')
}

fn bar(share: f64, width: usize) -> String {
    // As many as fit is the point.
    #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss, clippy::cast_precision_loss)]
    let full = (share.clamp(0.0, 1.0) * width as f64).round() as usize;
    let (full, rest) = ("━".repeat(full), "─".repeat(width - full));
    format!("{}{}", blue(&full), grey(&rest))
}

/// How much of a download is here.
#[derive(Debug, Clone)]
pub(crate) struct Arrived {
    since: Instant,
    /// What an earlier start got already.
    before: Option<u64>,
    /// Up to two moments, some seconds apart. A download starts slowly, so
    /// how fast it is now says more than how fast it was since the start.
    marks: Vec<(Instant, u64)>,
    now: u64,
    all: u64,
}

impl Arrived {
    pub(crate) fn new() -> Self {
        Self { since: Instant::now(), before: None, marks: Vec::new(), now: 0, all: 0 }
    }

    pub(crate) fn now(&mut self, now: u64, all: u64) {
        self.before.get_or_insert(now);
        (self.now, self.all) = (now, all);
        if self.marks.last().is_none_or(|(at, _)| at.elapsed() >= BETWEEN_MARKS) {
            self.marks.push((Instant::now(), now));
        }
        if self.marks.len() > 2 {
            self.marks.remove(0);
        }
    }

    pub(crate) fn percent(&self) -> u64 {
        (self.now * 100).checked_div(self.all).map_or(0, |percent| percent.min(100))
    }

    /// `412 of 1,013 MB`
    pub(crate) fn of(&self) -> String {
        format!("{} of {} MB", megabytes(self.now), megabytes(self.all))
    }

    #[allow(clippy::cast_precision_loss)]
    fn share(&self) -> f64 {
        if self.all == 0 { 0.0 } else { self.now as f64 / self.all as f64 }
    }

    /// Bytes a second, once that can be told.
    #[allow(clippy::cast_precision_loss)]
    fn rate(&self) -> Option<f64> {
        let start = (self.since, self.before.unwrap_or(0));
        let (at, had) = match self.marks.as_slice() {
            [older, _newer] => *older,
            _ => start,
        };
        let took = at.elapsed().as_secs_f64();
        let new = self.now.saturating_sub(had);
        (took > 1.0 && new > 0).then_some(new as f64 / took)
    }

    fn speed(&self) -> String {
        self.rate().map_or(String::new(), |rate| format!("{:.1} MB/s", rate / 1e6))
    }

    #[allow(clippy::cast_precision_loss)]
    fn left(&self) -> String {
        // The first seconds are the slowest, and would promise far too long.
        if self.since.elapsed() < BETWEEN_MARKS {
            return String::new();
        }
        let Some(rate) = self.rate() else { return String::new() };
        let minutes = self.all.saturating_sub(self.now) as f64 / rate / 60.0;
        match minutes {
            ..1.0 => "less than a minute left".to_owned(),
            _ => format!("about {minutes:.0} min left"),
        }
    }
}

pub(crate) fn megabytes(bytes: u64) -> String {
    let number = usize::try_from(bytes / 1_000_000).unwrap_or(usize::MAX);
    super::count(number, "", "")
}

/// `0.3s`, `14m 31s`
pub(crate) fn short(took: Duration) -> String {
    match took.as_secs() {
        ..60 => format!("{:.1}s", took.as_secs_f64()),
        all @ 60..3600 => format!("{}m {:02}s", all / 60, all % 60),
        all => format!("{}h {:02}m", all / 3600, all / 60 % 60),
    }
}

/// `41ms`, and from a second on as [`short`] says it.
fn brief(took: Duration) -> String {
    if took < Duration::from_secs(1) { format!("{}ms", took.as_millis()) } else { short(took) }
}

/// `18 min`
pub(crate) fn long(took: Duration) -> String {
    match took.as_secs() {
        all @ ..60 => format!("{} s", all.max(1)),
        all @ 60..3600 => format!("{} min", all / 60),
        all => format!("{} h {} min", all / 3600, all / 60 % 60),
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used)]
mod tests {
    use super::super::paint::finish;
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
        assert_eq!(console::strip_ansi_codes(&bar(0.5, 4)), "━━──");
    }

    #[test]
    fn a_download_that_got_faster_says_so() {
        let ago = |seconds| Instant::now().checked_sub(Duration::from_secs(seconds)).unwrap();
        let mut arrived = Arrived::new();
        arrived.now(0, 1_000_000_000);
        arrived.now(5_000_000, 1_000_000_000);
        assert_eq!(arrived.left(), "", "it is too early to tell");
        arrived.since = ago(20);
        arrived.marks = vec![(ago(10), 5_000_000), (ago(1), 90_000_000)];
        arrived.now(105_000_000, 1_000_000_000);
        assert_eq!(arrived.speed(), "10.0 MB/s");
        assert_eq!(arrived.left(), "about 1 min left");
    }

    #[test]
    fn a_pipe_gets_plain_lines() {
        let row = line(Mark::Done, "Folder", "shop · 412 files", "1.2s");
        assert_eq!(finish(&row, Surface::Pipe, 80), "✓ Folder    shop · 412 files  1.2s");
    }
}
