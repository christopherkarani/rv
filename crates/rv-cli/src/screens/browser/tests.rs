//! `rv browser` beside a box that is only a folder. Its browser is a script
//! that says what the real service says, and the person's own browser is
//! played by the test. The real ones meet in `rv-browser/tests`.

#![allow(clippy::unwrap_used, clippy::indexing_slicing, clippy::panic)]

use std::io::{BufRead as _, BufReader, Read as _, Write as _};
use std::net::TcpStream;
use std::process::Command;
use std::sync::mpsc::Sender;

use jiff::Timestamp;
use rv_box::ProjectCopy;
use rv_box::run::Record;
use rv_browser::Running;
use rv_core::Host;

use super::*;

struct World {
    home: tempfile::TempDir,
    paths: Paths,
    project: PathBuf,
}

/// A box that is at work for as long as this lives.
struct Work {
    run: Run,
    browser: Option<Running>,
}

impl World {
    fn new() -> Self {
        // A short path: sockets have to fit below it.
        let home = tempfile::tempdir_in("/tmp").unwrap();
        let folder = home.path().canonicalize().unwrap();
        let paths = Paths::at(folder.join(".rv"), &folder);
        let project = folder.join("shop");
        std::fs::create_dir(&project).unwrap();
        Self { home, paths, project }
    }

    fn work(&self) -> Work {
        std::fs::create_dir_all(self.paths.root()).unwrap();
        let run = Run::begin(&self.paths).unwrap();
        let (copy, _) = ProjectCopy::make(&self.project, run.folder()).unwrap();
        let record = Record {
            host: Host::Claude,
            started_at: Timestamp::now(),
            copy,
            keys: Vec::new(),
            seat: None,
            home: None,
        };
        run.write(&record).unwrap();
        Work { run, browser: None }
    }

    /// The same with its browser.
    fn browses(&self) -> Work {
        let mut work = self.work();
        let mut python = Command::new("python3");
        python.arg(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/common/browser.py"));
        let browser = rv_browser::Browser::signed_out(Logins::of(&self.project, &self.paths));
        let socket = work.run.folder().join(SOCKET);
        work.browser = Some(browser.start(python, &[], &socket).unwrap());
        work
    }

    fn share(&self, site: &str, opens: Opens<'_>) -> End {
        self.session(Some(&Site::parse(site).unwrap()), opens)
    }

    fn session(&self, site: Option<&Site>, opens: Opens<'_>) -> End {
        let boxes = boxes(&self.project, &self.paths).unwrap();
        session(&boxes[0].folder, site, "Claude", &Interrupt::default(), opens).unwrap()
    }

    fn forget(&self, site: &str) -> bool {
        let site = Site::parse(site).unwrap();
        forget(&site, &self.project, &self.paths).unwrap() == ExitCode::SUCCESS
    }
}

/// What the page in the person's browser does.
struct Page {
    place: String,
    session: String,
    screen: BufReader<TcpStream>,
}

impl Page {
    fn open(address: &str) -> Self {
        let (place, key) = address.strip_prefix("http://").unwrap().split_once("/#").unwrap();
        let mut start = Self::ask(place, "POST /start", "", key);
        let mut answer = String::new();
        start.read_to_string(&mut answer).unwrap();
        let session = answer.split("\r\n\r\n").nth(1).unwrap().to_owned();
        let screen = BufReader::new(Self::ask(place, "GET /screen", &session, ""));
        Self { place: place.to_owned(), session, screen }
    }

    fn ask(place: &str, what: &str, session: &str, body: &str) -> TcpStream {
        let mut stream = TcpStream::connect(place).unwrap();
        let head = format!(
            "{what} HTTP/1.1\r\nHost: {place}\r\nX-Rv-Session: {session}\r\nConnection: close\r\n\
             Content-Length: {}\r\n\r\n{body}",
            body.len()
        );
        stream.write_all(head.as_bytes()).unwrap();
        stream
    }

    fn waits_for(&mut self, text: &str) {
        let mut line = String::new();
        while !line.contains(text) {
            line.clear();
            assert!(self.screen.read_line(&mut line).unwrap() > 0, "no {text:?} on the page");
        }
    }

    fn says(&self, does: &str) {
        let body = format!("[{{\"do\": \"{does}\"}}]");
        let mut answer = String::new();
        let mut stream = Self::ask(&self.place, "POST /say", &self.session, &body);
        stream.read_to_string(&mut answer).unwrap();
        assert!(answer.starts_with("HTTP/1.1 204"), "{answer}");
    }
}

/// Opens the window as a browser of its own would, and does this there.
fn does(acts: fn(Page)) -> impl Fn(&str) -> bool {
    move |address: &str| {
        let address = address.to_owned();
        std::thread::spawn(move || acts(Page::open(&address)));
        true
    }
}

#[test]
fn a_person_watches_until_the_window_is_closed() {
    let world = World::new();
    let _work = world.browses();
    let end = world.session(
        None,
        &does(|mut page| {
            page.waits_for("localhost:3000");
            page.waits_for("\"frame\"");
        }),
    );
    assert_eq!(end, End::Closed { is_typed: false });
}

#[test]
fn a_person_signs_in_and_out() {
    let world = World::new();
    let _work = world.browses();
    let end = world.share(
        "staging.shop.com",
        &does(|mut page| {
            page.waits_for("\"site\": \"staging.shop.com\"");
            page.says("done");
            page.waits_for("\"shared\"");
        }),
    );
    assert_eq!(end, End::Shared { lost: None });

    let end = world.share(
        "shop.com",
        &does(|mut page| {
            page.waits_for("\"site\": \"shop.com\"");
            page.says("cancel");
            page.waits_for("\"unshared\"");
        }),
    );
    assert_eq!(end, End::Unshared);
    let end = world.share("down.example.com", &does(|mut page| page.waits_for("\"error\"")));
    assert_eq!(end, End::Refused("could not open https://down.example.com/".to_owned()));
    let end = world.share("shop.com", &does(|mut page| page.waits_for("\"site\": \"shop.com\"")));
    assert_eq!(end, End::Closed { is_typed: false });

    assert!(!world.forget("shop.com"));
    assert!(world.forget("staging.shop.com"));
    assert!(!world.forget("staging.shop.com"));
}

#[test]
fn a_box_that_ends_closes_the_window() {
    let world = World::new();
    let mut work = world.browses();
    let (tell, told): (Sender<()>, _) = channel();
    let opens = move |address: &str| {
        let (address, tell) = (address.to_owned(), tell.clone());
        std::thread::spawn(move || {
            let mut page = Page::open(&address);
            page.waits_for("\"state\"");
            tell.send(()).unwrap();
            // Until rv closes it.
            let _ = page.screen.read_to_end(&mut Vec::new());
        });
        true
    };
    let end = std::thread::scope(|scope| {
        let browser = work.browser.take();
        scope.spawn(move || {
            told.recv().unwrap();
            drop(browser);
        });
        world.session(None, &opens)
    });
    assert_eq!(end, End::Gone);
}

#[test]
fn without_a_browser_it_says_what_to_do() {
    let world = World::new();
    let site = Site::parse("shop.com");
    let look = || watch(None, &world.project, &world.paths, &|_| panic!("a window")).unwrap();
    std::fs::create_dir_all(world.paths.root()).unwrap();
    assert_eq!(look(), ExitCode::FAILURE);
    let _work = world.work();
    assert_eq!(look(), ExitCode::FAILURE);
    // Somebody else's box is not shown.
    let _browses = world.browses();
    let blog = world.home.path().canonicalize().unwrap().join("blog");
    let opens = |_: &str| panic!("a window");
    assert_eq!(watch(site.as_ref(), &blog, &world.paths, &opens).unwrap(), ExitCode::FAILURE);
}

#[test]
fn a_site_is_named_as_a_person_would() {
    let site = named(Some("https://Staging.shop.com/login"), "share").unwrap();
    assert_eq!(site.name(), "staging.shop.com");
    for (typed, says) in [
        (None, "Name the site to share, such as staging.shop.com."),
        (Some("localhost:3000"), "Your own localhost pages need no sharing."),
        (Some("shop"), "shop isn't a website's name."),
    ] {
        let why = named(typed, "share").unwrap_err();
        assert!(why.to_string().starts_with(says), "{why}");
        assert_eq!(why.exit_code(), 64);
    }
}
