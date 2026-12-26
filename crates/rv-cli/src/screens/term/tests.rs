//! The screens beside the pictures that were agreed on, at three sizes, and
//! what the keys do.
//!
//! `tests/pictures/term` holds the agreed mockup as text: a picked row begins with `>`
//! and a filled word stands in brackets.
//!
//! Three things in them are not the mockup's, and were agreed on 26 December
//! 2026: an undo says that a file "was changed after the box ended" and not who
//! did it, a narrow "New agent" wraps its last sentence, and an old group of
//! quiet steps names its files one by one.

use std::path::Path;

use jiff::civil::date;
use jiff::tz::TimeZone;
use jiff::{SignedDuration, Timestamp};
use rv_core::Host;

use super::log;
use super::state::{Deed, Only, Sheet, Tab, Term};
use super::world::{Back, Changed, Did, Needs, Run, Said, Since, Step, Stopped, World};
use crate::look::{Key, still};

/// The mockup's clock stands at 14:32.
fn start() -> Timestamp {
    let today = date(2026, 6, 10).at(14, 32, 0, 0);
    TimeZone::system().to_timestamp(today).unwrap()
}

fn at(seconds: i64) -> Timestamp {
    start() + SignedDuration::from_secs(seconds)
}

struct Made {
    world: World,
    seconds: i64,
    fed: usize,
    ids: usize,
}

const PUSH: [&str; 4] = [
    "Overwrites commits on the remote that others may have built on.",
    "git push --force-with-lease",
    "stops when the remote has commits you haven't seen",
    "git/overwrite-remote",
];
const RESET: [&str; 4] = [
    "Throws away changes you haven't committed.",
    "git stash",
    "keeps them, and git stash pop brings them back",
    "git/discard-changes",
];
const HOME: [&str; 4] =
    ["Deletes your home folder.", "name the folder you mean", "", "folders/home"];
const DOTENV: [&str; 4] = [
    "Opens .env, which holds keys.",
    "rv2 keys",
    "shows which keys there are, not what is in them",
    "secrets/dotenv",
];

/// Its path, and how many lines came and went.
type File = (&'static str, usize, usize);

/// What arrives while one looks: whose, what it did, and a file with its lines.
const LIVE: [(&str, Did, &str, Option<File>); 10] = [
    ("a", Did::Wrote, "src/cart.ts", Some(("src/cart.ts", 55, 6))),
    ("b", Did::Ran, "npm test", None),
    ("a", Did::Ran, "npm test -- cart", None),
    ("a", Did::Used, "Stripe key at api.stripe.com", None),
    ("b", Did::Ran, "rm -rf dist/old", None),
    ("a", Did::Wrote, "src/api.ts", Some(("src/api.ts", 19, 8))),
    ("b", Did::Ran, "git push --force origin main", None),
    ("a", Did::Ran, "npm run build", None),
    ("b", Did::Ran, "git push --force-with-lease", None),
    ("a", Did::Ran, "git commit -am \"Remember the cart\"", None),
];

fn changed((path, added, removed): (&str, usize, usize)) -> Changed {
    Changed { path: path.to_owned(), added, removed }
}

impl Made {
    fn step(&mut self, seconds: i64, did: Did, what: &str) -> Step {
        self.ids += 1;
        let id = format!("e{:04}", self.ids);
        let what = what.to_owned();
        Step {
            id,
            at: at(seconds),
            did,
            what,
            stop: None,
            back: None,
            no_copy: None,
            said: Said::default(),
        }
    }

    fn stop(&mut self, seconds: i64, what: &str, why: [&str; 4]) -> Step {
        let [harm, safer, note, rule] = why.map(str::to_owned);
        let stop = Some(Stopped { harm, safer, note, rule, micros: 1200, part: String::new() });
        Step { stop, ..self.step(seconds, Did::Ran, what) }
    }

    fn kept(&mut self, seconds: i64, did: Did, what: &str, much: &str, will: &str) -> Step {
        let step = self.step(seconds, did, what);
        let back = Back {
            copy: format!("copy {}", step.id),
            much: much.to_owned(),
            will: will.to_owned(),
            names: Vec::new(),
            again: format!("Takes away {} again", what.trim_start_matches("rm -rf ")),
            undone: false,
            missing: String::new(),
        };
        Step { back: Some(back), ..step }
    }

    fn home(&mut self, seconds: i64, files: usize) -> Step {
        let (did, what) = super::now::came_home(files);
        let will = format!("{files} files go back to before the box");
        self.kept(seconds, did, &what, &format!("{files} files"), &will)
    }

    fn add(&mut self, key: &str, who: Host, place: &str, in_box: bool, times: (i64, Option<i64>)) {
        self.world.runs.push(Run {
            key: key.to_owned(),
            host: Some(who),
            who: crate::look::agent(who).to_owned(),
            place: place.to_owned(),
            project: None,
            in_box,
            began: at(times.0),
            ended: times.1.map(at),
            steps: Vec::new(),
            files: Vec::new(),
            keys: Vec::new(),
        });
    }

    fn last(&mut self) -> &mut Run {
        self.world.runs.last_mut().unwrap()
    }

    /// Steps so many seconds apart, the last one `gap` before `end`.
    fn steps(&mut self, end: i64, gap: i64, steps: &[(Did, &str)]) {
        for (number, (did, what)) in steps.iter().enumerate() {
            let left = i64::try_from(steps.len() - number).unwrap();
            let step = self.step(end - left * gap, *did, what);
            self.last().steps.push(step);
        }
    }

    /// The quiet steps of a run that is over: many of each, at one time.
    fn quiet(&mut self, groups: &[(Did, &[&str], usize)], (began, end): (i64, i64)) {
        let many = i64::try_from(groups.len()).unwrap();
        for (number, (did, whats, times)) in groups.iter().enumerate() {
            let when = end - 60 - i64::try_from(number).unwrap() * (end - began - 60) / many;
            for turn in 0..*times {
                let what = match whats {
                    [] => format!("src/part-{turn}.ts"),
                    some => some[turn % some.len()].to_owned(),
                };
                let step = self.step(when, *did, &what);
                self.last().steps.push(step);
            }
        }
    }

    fn also(&mut self, steps: Vec<Step>) {
        let run = self.last();
        run.steps.extend(steps);
        run.steps.sort_by_key(|step| step.at);
    }

    fn feed(&mut self, many: usize) {
        for (whose, did, what, file) in LIVE.into_iter().skip(self.fed).take(many) {
            self.fed += 1;
            self.seconds += 23;
            self.world.now = at(self.seconds);
            let step = match what {
                "git push --force origin main" => self.stop(self.seconds, what, PUSH),
                "rm -rf dist/old" => {
                    let will = "14 files come back to dist/old";
                    self.kept(self.seconds, did, what, "14 files", will)
                }
                _ => self.step(self.seconds, did, what),
            };
            let Some(run) = self.world.runs.iter_mut().find(|run| run.key == whose) else { break };
            run.steps.push(step);
            if let Some(file) = file {
                match run.files.iter_mut().find(|old| old.path == file.0) {
                    Some(old) => *old = changed(file),
                    None => run.files.push(changed(file)),
                }
            }
        }
    }

    fn without(&mut self, key: &str) {
        self.world.runs.retain(|run| run.key != key);
    }
}

/// The world of the mockup.
fn made() -> Made {
    use Did::{Ran, Read, Wrote};
    let world = World { now: start(), runs: Vec::new(), needs: None, since: [].into() };
    let mut made = Made { world, seconds: 0, fed: 0, ids: 0 };

    made.add("a", Host::Claude, "~/shop", true, (-1080, None));
    made.steps(
        -20,
        74,
        &[
            (Read, "src/cart.ts"),
            (Read, "src/api.ts"),
            (Ran, "grep -rn \"localStorage\" src"),
            (Wrote, "src/store.ts"),
            (Ran, "npm test"),
            (Read, "test/cart.test.ts"),
            (Wrote, "src/cart.ts"),
            (Ran, "npm test -- cart"),
            (Ran, "npm run dev"),
            (Wrote, "src/cart.ts"),
            (Ran, "curl -s localhost:3000/cart"),
            (Ran, "npx tsc --noEmit"),
        ],
    );
    made.last().files = [("src/cart.ts", 41, 6), ("src/store.ts", 22, 0)].map(changed).into();
    made.last().keys = vec!["Stripe".to_owned()];

    made.add("b", Host::Codex, "~/api", false, (-240, None));
    made.steps(
        -30,
        34,
        &[
            (Ran, "git status"),
            (Ran, "ls dist"),
            (Ran, "rg \"dist/old\" -l"),
            (Wrote, "src/routes.ts"),
            (Ran, "npm run build"),
            (Ran, "git diff --stat"),
        ],
    );
    made.last().files = vec![changed(("src/routes.ts", 0, 0))];

    let times = (-12_600, -10_920);
    made.add("c", Host::Claude, "~/shop", true, (times.0, Some(times.1)));
    made.quiet(
        &[
            (Wrote, &["src/checkout.ts"], 9),
            (Wrote, &["src/api.ts"], 3),
            (Wrote, &["a.ts", "b.ts", "c.ts", "d.ts", "e.ts", "f.ts"], 7),
            (Ran, &["npm test -- checkout"], 14),
            (Ran, &["npx tsc --noEmit"], 8),
            (Ran, &["rg \"price\" src"], 5),
            (Ran, &["git diff"], 6),
            (Read, &[], 31),
        ],
        times,
    );
    let steps = vec![made.stop(-11_800, "git reset --hard", RESET), made.home(-10_920, 8)];
    let copy = steps[1].back.as_ref().unwrap().copy.clone();
    let since =
        Since { says: "src/api.ts was changed after".to_owned(), what: "the box ended".to_owned() };
    made.world.since.insert(copy, since);
    made.also(steps);
    made.last().files = [
        ("src/checkout.ts", 118, 0),
        ("src/api.ts", 12, 3),
        ("src/money.ts", 34, 0),
        ("src/routes.ts", 4, 1),
        ("src/cart.css", 22, 5),
        ("test/checkout.test.ts", 61, 0),
        ("test/money.test.ts", 28, 0),
        ("README.md", 6, 0),
    ]
    .map(changed)
    .into();

    let times = (-17_600, -17_060);
    made.add("d", Host::Pi, "~/blog", true, (times.0, Some(times.1)));
    made.quiet(
        &[
            (Ran, &["npm run build -- --profile"], 4),
            (Ran, &["npx lighthouse localhost:4000"], 3),
            (Read, &[], 14),
        ],
        times,
    );

    let times = (-19_400, -19_100);
    made.add("e", Host::Claude, "~/api", false, (times.0, Some(times.1)));
    made.quiet(
        &[
            (Ran, &["du -sh node_modules/*"], 22),
            (Ran, &["df -h"], 3),
            (Ran, &["docker image ls"], 2),
            (Read, &[], 37),
        ],
        times,
    );
    let what = "rm -rf node_modules/.cache";
    let steps = vec![
        made.stop(-19_300, "rm -rf ~", HOME),
        made.kept(-19_200, Ran, what, "310 files", "310 files come back"),
    ];
    made.also(steps);

    let times = (-77_100, -76_200);
    made.add("y", Host::Opencode, "~/infra", false, (times.0, Some(times.1)));
    made.quiet(
        &[(Ran, &["terraform plan"], 3), (Ran, &["kubectl get pods"], 6), (Read, &[], 9)],
        times,
    );
    let steps = vec![made.stop(-76_320, "cat .env", DOTENV), made.step(-76_290, Ran, "rv2 keys")];
    made.also(steps);

    let times = (-82_100, -81_000);
    made.add("z", Host::Claude, "~/blog", true, (times.0, Some(times.1)));
    made.quiet(
        &[
            (Wrote, &["theme/base.css"], 11),
            (Wrote, &["a.css", "b.css", "c.css", "d.css"], 8),
            (Ran, &["npm run dev"], 2),
            (Read, &[], 26),
        ],
        times,
    );
    let mut home = made.home(-81_000, 5);
    home.back.as_mut().unwrap().undone = true;
    made.also(vec![home]);
    made.last().files = [
        ("theme/base.css", 140, 96),
        ("theme/post.css", 31, 12),
        ("theme/home.css", 18, 4),
        ("layout.html", 9, 9),
        ("config.toml", 1, 1),
    ]
    .map(changed)
    .into();
    made
}

fn five(made: &mut Made) {
    use Did::{Ran, Read, Wrote};
    made.add("f", Host::Claude, "~/docs", true, (-420, None));
    let steps = [(Read, "CHANGELOG.md"), (Wrote, "CHANGELOG.md"), (Ran, "npx prettier --check .")];
    made.steps(-6, 19, &steps);
    made.last().files = vec![changed(("CHANGELOG.md", 31, 0))];
    made.add("g", Host::Opencode, "~/infra", true, (-900, None));
    made.steps(-6, 19, &[(Read, "main.tf"), (Ran, "terraform validate"), (Ran, "terraform plan")]);
    made.add("h", Host::Pi, "~/blog", false, (-65, None));
    made.steps(-6, 19, &[(Ran, "npm run dev"), (Read, "src/feed.ts")]);
}

fn on(made: Made) -> Term {
    let mut term = Term::new(made.world);
    term.computer = "Mac";
    term
}

fn fed(many: usize) -> Term {
    let mut made = made();
    made.feed(many);
    on(made)
}

fn log_of(term: &mut Term, wanted: impl Fn(&log::Row, &Term) -> bool) {
    let rows = log::rows(term);
    let key = rows.iter().find(|row| wanted(row, term)).unwrap().key.clone();
    term.hold(key);
}

fn step_of<'a>(row: &log::Row, term: &'a Term) -> Option<&'a Step> {
    term.world.runs[row.run].steps.get(row.step()?)
}

fn ask(term: &mut Term) {
    let (run, step, _) = term.undoable().unwrap();
    term.sheet = Some(Sheet::Undo { run, step, since: None });
}

/// One of the mockup's scenes.
fn scene(name: &str) -> Term {
    let stopped =
        |term: &Term| term.world.run("b").unwrap().stops().next().map(|step| step.id.clone());
    let mut term = match name {
        "five" => {
            let mut made = made();
            five(&mut made);
            made.feed(4);
            on(made)
        }
        "live" | "new" | "help" => fed(4),
        "page" => fed(5),
        "page-done" => fed(0),
        "needs" => {
            let mut made = made();
            made.without("b");
            made.feed(1);
            made.world.needs = Some(Needs {
                who: "Codex".to_owned(),
                todo: "Open Codex, type /hooks and say yes to rv.".to_owned(),
                types: "/hooks".to_owned(),
                until: "Until then rv does not see its commands.".to_owned(),
            });
            on(made)
        }
        "rest" => {
            let mut made = made();
            made.feed(10);
            made.without("b");
            let home = made.home(230, 3);
            let run = &mut made.world.runs[0];
            run.ended = Some(at(230));
            run.steps.push(home);
            made.world.now = at(830);
            on(made)
        }
        _ => fed(9),
    };
    let is_log = name.starts_with("log") || name.starts_with("find") || name.starts_with("undo");
    if is_log {
        term.tab = Tab::Log;
    }
    match name {
        "page" => term.page = Some("a".to_owned()),
        "page-step" | "page-open" => {
            term.page = Some("b".to_owned());
            term.step = stopped(&term);
            term.open = term.step.clone().filter(|_| name == "page-open");
        }
        "page-done" => {
            term.page = Some("c".to_owned());
            term.step = term.world.run("c").unwrap().landing().map(|step| step.id.clone());
        }
        "log-stop" => {
            log_of(&mut term, |row, term| step_of(row, term).is_some_and(Step::is_stop));
        }
        "log-quiet" => log_of(&mut term, |row, _| row.step().is_none()),
        "log-home" => {
            let is_home = |step: &Step| step.did == Did::Home;
            log_of(&mut term, |row, term| step_of(row, term).is_some_and(is_home));
        }
        "log-last" => {
            let last = log::rows(&term).last().unwrap().key.clone();
            term.hold(last);
        }
        "log-all" => term.all = true,
        "log-back" => term.only = Only::Back,
        "log-stops" => term.only = Only::Stops,
        "find" => term.find = Some("api.ts".to_owned()),
        "find-none" => term.find = Some("zebra".to_owned()),
        "undo" => {
            term.only = Only::Back;
            ask(&mut term);
        }
        "undo-home" => {
            term.only = Only::Back;
            let second = log::rows(&term)[1].key.clone();
            term.hold(second);
            ask(&mut term);
        }
        "new" => {
            let project = Path::new("/").to_owned();
            term.sheet = Some(Sheet::New { at: 1, project, place: "~/shop".to_owned() });
        }
        "help" => term.sheet = Some(Sheet::Keys),
        _ => {}
    }
    term
}

fn pictures(size: &str) -> Vec<(String, String)> {
    let folder = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/pictures/term");
    let text = std::fs::read_to_string(folder.join(format!("{size}.txt"))).unwrap();
    let scenes = text.split("=== ").skip(1);
    scenes.filter_map(|one| one.split_once('\n')).map(|(a, b)| (a.into(), b.into())).collect()
}

fn compare(size: &str, columns: usize, rows: usize) {
    let mut wrong = String::new();
    let pictures = pictures(size);
    assert_eq!(pictures.len(), 22);
    for (name, picture) in pictures {
        let mut term = scene(&name);
        // The list finds its place as it did in the mockup.
        for _ in 0..3 {
            term.draw(columns, rows);
        }
        let drawn = still(&term.draw(columns, rows), columns);
        assert_eq!(drawn.lines().count(), rows, "{size} {name}");
        for (number, (is, should)) in drawn.lines().zip(picture.lines()).enumerate() {
            if is != should {
                wrong.push_str(&format!(
                    "{size} {name} {number}\n  is     {is}\n  should {should}\n"
                ));
            }
        }
    }
    assert!(wrong.is_empty(), "\n{wrong}");
}

#[test]
fn a_wide_window_looks_as_agreed() {
    compare("132x34", 132, 34);
}

#[test]
fn a_usual_window_looks_as_agreed() {
    compare("80x24", 80, 24);
}

#[test]
fn a_narrow_window_looks_as_agreed() {
    compare("46x34", 46, 34);
}

fn press(term: &mut Term, keys: &[Key]) -> Option<Deed> {
    keys.iter().fold(None, |_, key| {
        term.draw(80, 24);
        term.press(*key)
    })
}

fn typed(term: &mut Term, text: &str) {
    for letter in text.chars() {
        assert_eq!(press(term, &[Key::Letter(letter)]), None);
    }
}

#[test]
fn enter_goes_in_and_esc_comes_back() {
    let mut term = fed(9);
    press(&mut term, &[Key::Down, Key::Enter]);
    assert_eq!(term.page.as_deref(), Some("b"));
    // Up from the end is the newest step.
    press(&mut term, &[Key::Up, Key::Enter]);
    assert!(term.open.is_some() && term.open == term.step);
    press(&mut term, &[Key::Escape]);
    assert!(term.open.is_none() && term.page.is_some());
    press(&mut term, &[Key::Escape]);
    assert_eq!((term.page.as_deref(), term.at()), (None, 1));
    // Esc on the first screen leaves nothing by accident.
    assert_eq!(press(&mut term, &[Key::Escape]), None);
    assert_eq!(press(&mut term, &[Key::Letter('q')]), Some(Deed::Quit));
    assert_eq!(press(&mut term, &[Key::Leave]), Some(Deed::Quit));
}

#[test]
fn letters_are_only_letters_while_one_looks_for_something() {
    let mut term = fed(9);
    press(&mut term, &[Key::Letter('/')]);
    typed(&mut term, "quja");
    assert_eq!(term.find.as_deref(), Some("quja"));
    press(&mut term, &[Key::Back; 4]);
    typed(&mut term, "rm -rf dist");
    assert_eq!(log::rows(&term).len(), 1);
    press(&mut term, &[Key::Escape]);
    assert_eq!((term.find.as_deref(), term.tab), (None, Tab::Log));
}

#[test]
fn nothing_comes_back_before_a_yes() {
    let mut term = fed(9);
    term.tab = Tab::Log;
    term.only = Only::Back;
    assert_eq!(press(&mut term, &[Key::Letter('u')]), None);
    assert!(matches!(term.sheet, Some(Sheet::Undo { since: None, .. })));
    // Esc leaves it.
    assert_eq!(press(&mut term, &[Key::Escape]), None);
    assert!(term.sheet.is_none());
    let deed = press(&mut term, &[Key::Letter('u'), Key::Enter]);
    let copy = term.world.run("b").unwrap().steps.iter().find_map(|step| step.back.clone());
    assert_eq!(deed, Some(Deed::PutBack(copy.unwrap().copy)));
    // While it is being done no key does anything, but Ctrl-C leaves.
    assert_eq!(press(&mut term, &[Key::Enter]), None);
    assert_eq!(press(&mut term, &[Key::Escape]), None);
    assert!(term.sheet.is_some());
}

#[test]
fn c_copies_the_safer_command() {
    let mut term = fed(9);
    assert_eq!(press(&mut term, &[Key::Letter('c')]), None);
    term.tab = Tab::Log;
    term.only = Only::Stops;
    let safer = "git push --force-with-lease".to_owned();
    assert_eq!(press(&mut term, &[Key::Letter('c')]), Some(Deed::Copy(safer)));
}

#[test]
fn a_new_agent_starts_in_the_project_one_looks_at() {
    let mut term = fed(1);
    let folder = tempfile::tempdir().unwrap();
    let project = folder.path().to_owned();
    // Without a project there is nowhere to start it.
    assert_eq!(press(&mut term, &[Key::Letter('n')]), None);
    assert!(term.sheet.is_none() && term.toast.is_some());
    term.here = Some((project.clone(), "~/here".to_owned()));
    let deed = press(&mut term, &[Key::Letter('n'), Key::Down, Key::Enter]);
    assert_eq!(deed, Some(Deed::Start(Host::Codex, project)));
    let other = tempfile::tempdir().unwrap();
    term.world.runs[0].project = Some(other.path().to_owned());
    press(&mut term, &[Key::Enter]);
    let deed = press(&mut term, &[Key::Letter('n'), Key::Enter]);
    assert_eq!(deed, Some(Deed::Start(Host::Claude, other.path().to_owned())));
}

#[test]
fn the_picked_line_stays_when_others_come() {
    let mut made = made();
    made.feed(5);
    let mut term = on(made);
    term.tab = Tab::Log;
    press(&mut term, &[Key::Down]);
    let picked = term.picked.clone();
    let y = |term: &mut Term| {
        let drawn = still(&term.draw(80, 24), 80);
        drawn.lines().position(|line| line.starts_with('>')).unwrap()
    };
    let before = y(&mut term);
    let mut later = self::made();
    later.feed(9);
    term.learn(later.world);
    let after = y(&mut term);
    assert_eq!((term.picked.clone(), after), (picked, before));
    assert!(still(&term.draw(80, 24), 80).contains("new ↑"));
}

#[test]
fn every_size_is_drawn_in_full() {
    for (columns, rows) in [(20, 6), (30, 10), (59, 12), (60, 20), (109, 24), (110, 12), (240, 70)]
    {
        for name in [
            "five",
            "page",
            "page-open",
            "page-done",
            "log-stop",
            "undo-home",
            "help",
            "new",
            "needs",
            "rest",
        ] {
            let mut term = scene(name);
            let lines = term.draw(columns, rows);
            assert_eq!(lines.len(), rows, "{name} {columns}x{rows}");
            assert!(lines.iter().all(|line| line.width() <= columns), "{name} {columns}x{rows}");
        }
    }
}

#[test]
fn a_long_word_is_wrapped_and_never_lost() {
    let text = "日本語".repeat(9);
    let lines = super::draw::wrap(&text, 7);
    assert_eq!(lines.concat(), text);
    assert!(lines.iter().all(|line| crate::look::width(line) <= 7), "{lines:?}");
    assert_eq!(super::draw::wrap("a bb ccc", 4), ["a bb", "ccc"]);
}

/// What agents really type: long, chained, and the same again and again.
fn long_day() -> Made {
    use Did::{Ran, Read};
    let world = World { now: start(), runs: Vec::new(), needs: None, since: [].into() };
    let mut made = Made { world, seconds: 0, fed: 0, ids: 0 };
    made.add("long", Host::Claude, "~/work", false, (-50_000, Some(-2_700)));
    let watch = "gh run view 4100 --repo me/shop --json status,conclusion,jobs 2>&1 | head -c 900";
    let again = "cd ~/work/.build-7/shop && gh run cancel 4100 --repo me/shop 2>&1; sleep 5; \
                 gh run view 4100 --repo me/shop --json status,conclusion";
    let push = "cd ~/work/.build-7/shop && git fetch -q origin main 2>&1 | tail -2; \
                git push --force origin main 2>&1 | tail -4; git log --oneline -1";
    let build = "cd ~/work/.build-7/shop && npm ci --silent > /dev/null 2>&1 && \
                 rm -f notes/old-plan.md && npm run build 2>&1 | tail -20";
    let steps: [(i64, Did, &str); 9] = [
        (-49_900, Ran, "cd ~/work/.build-7/shop && git status --short | head -20; git log -3"),
        (-49_800, Ran, watch),
        (-49_700, Ran, watch),
        (-49_600, Ran, watch),
        (-20_000, Read, "~/work/.build-7/shop/packages/checkout/src/components/cart/total.ts"),
        (-19_900, Ran, again),
        (-19_800, Ran, again),
        (-2_800, Ran, "for i in $(seq 1 18); do grep -q done out.log && break; sleep 10; done"),
        (-2_700, Ran, "npm test 2>&1 | tail -5"),
    ];
    for (seconds, did, what) in steps {
        let step = made.step(seconds, did, what);
        made.last().steps.push(step);
    }
    let mut stop = made.stop(-19_700, push, PUSH);
    stop.stop.as_mut().unwrap().part = "git push --force origin main".to_owned();
    let mut kept = made.kept(-19_600, Ran, build, "1 file", "notes/old-plan.md comes back");
    kept.back.as_mut().unwrap().names = vec!["notes/old-plan.md".to_owned()];
    made.also(vec![stop, kept]);
    made
}

fn seen(term: &mut Term, columns: usize) -> String {
    still(&term.draw(columns, 34), columns)
}

#[test]
fn long_commands_read_well_on_a_page() {
    let mut term = on(long_day());
    term.page = Some("long".to_owned());
    for columns in [132, 80, 46] {
        let page = seen(&mut term, columns);
        let has = |what: &str| assert!(page.contains(what), "{columns}: no {what}\n{page}");
        has("gh run view 4100");
        has("×3");
        has("hours later");
        has("git push --force origin main");
        if columns == 132 {
            has("gh run cancel 4100, gh run view 4100 ×2");
            has("↶ notes/old-plan.md");
            has("rm notes/old-plan.md, npm ci");
        }
        assert!(!page.contains("cd ~/work") && !page.contains("2>&1"), "{page}");
    }
    // A step that stands among the same ones is found from the log.
    term.step = Some(term.world.runs[0].steps[2].id.clone());
    let page = seen(&mut term, 132);
    assert!(page.contains("Ran 3 times") && page.contains("--json"), "{page}");
}

#[test]
fn the_log_tells_long_commands_in_short_and_finds_all_of_them() {
    let mut term = on(long_day());
    term.tab = Tab::Log;
    term.all = true;
    for columns in [132, 80, 46] {
        let log = seen(&mut term, columns);
        assert!(log.contains("git push --force origin main"), "{log}");
    }
    term.find = Some("--silent".to_owned());
    let log = seen(&mut term, 132);
    assert!(log.contains("… ci --silent"), "{log}");
}

#[test]
fn a_long_run_that_is_over_folds_its_quiet_steps_and_shows_them() {
    let mut made = long_day();
    for at in 0..30 {
        let step = made.step(-2_600 + at, Did::Ran, &format!("gh run rerun {at} --repo me/shop"));
        made.last().steps.push(step);
    }
    let mut term = on(made);
    term.page = Some("long".to_owned());
    let page = seen(&mut term, 132);
    assert!(page.contains("39 quiet commands ran"), "{page}");
    for _ in 0..3 {
        term.press(Key::Up);
    }
    let page = seen(&mut term, 132);
    assert!(page.contains("⏎ show them"), "{page}");
    term.press(Key::Enter);
    let page = seen(&mut term, 132);
    assert!(page.contains("⏎ fold them") && page.contains("hours later"), "{page}");
}
