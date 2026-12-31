//! A page that an agent serves in its box opens at the same address in the
//! person's own browser.
//!
//! Two rvs talk over one pipe, the one between [`Ports::start`] and
//! [`inside`]. The one inside says on which ports the agent's programs listen.
//! The one outside listens on the same ones, for this computer alone, and
//! sends what a web browser says there through the pipe.
//!
//! A sign-in comes back that way too: the browser of the person ends on an
//! address of this computer, on which the agent waits in its box.

use std::collections::HashMap;
use std::io::{self, BufReader, ErrorKind, Read, Write};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, Shutdown, SocketAddr, TcpListener, TcpStream};
use std::ops::Range;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicUsize, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::Duration;

/// What rv calls itself with inside. Nobody types it.
pub const WORD: &str = "box-ports";

/// Those a person or a framework chose by number. Higher ones are given out
/// by the system, to programs that talk among themselves.
const CHOSEN: Range<u16> = 1024..32_768;
const MOST_PORTS: usize = 32;
const MOST_CONNECTIONS: usize = 128;
/// The most that waits on one side for a program that reads slowly.
const ROOM: usize = 256 * 1024;
const PIECE: usize = 32 * 1024;
/// The most that a browser says before the page it wants, with its cookies.
const MOST_HEAD: usize = 256 * 1024;
const LOOK: Duration = Duration::from_secs(1);
/// A port that was taken outside is tried again after so many looks.
const AGAIN: u32 = 5;
const TO_CONNECT: Duration = Duration::from_secs(2);

/// What a port of the box is open for.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum For {
    /// Whatever a browser wants there.
    Pages,
    /// Only the last step of a sign-in.
    SignIns,
}

type Open = Vec<(u16, For)>;

/// What goes over the pipe. The number is that of a connection.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Said {
    /// The ports that programs in the box listen on.
    Listens(Open),
    /// Somebody outside connects to this port.
    Opens(u32, u16),
    Bytes(u32, Vec<u8>),
    /// So many bytes went on to the program, so that there is room for more.
    Took(u32, u32),
    /// Nothing more comes this way.
    Ends(u32),
    Gone(u32),
}

impl Said {
    fn write(&self, to: &mut impl Write) -> io::Result<()> {
        let (kind, id, bytes) = match self {
            Self::Listens(ports) => {
                let one = |(port, what): &(u16, For)| {
                    let [high, low] = port.to_be_bytes();
                    [high, low, u8::from(*what == For::SignIns)]
                };
                (0, 0, ports.iter().flat_map(one).collect())
            }
            Self::Opens(id, port) => (1, *id, port.to_be_bytes().to_vec()),
            Self::Bytes(id, bytes) => (2, *id, bytes.clone()),
            Self::Took(id, count) => (3, *id, count.to_be_bytes().to_vec()),
            Self::Ends(id) => (4, *id, Vec::new()),
            Self::Gone(id) => (5, *id, Vec::new()),
        };
        let long = u32::try_from(bytes.len()).map_err(|_| ErrorKind::InvalidInput)?;
        let mut all = vec![kind];
        all.extend(id.to_be_bytes());
        all.extend(long.to_be_bytes());
        all.extend(bytes);
        to.write_all(&all)?;
        to.flush()
    }

    fn read(from: &mut impl Read) -> io::Result<Self> {
        let (mut kind, mut id, mut long) = ([0; 1], [0; 4], [0; 4]);
        from.read_exact(&mut kind)?;
        from.read_exact(&mut id)?;
        from.read_exact(&mut long)?;
        let (id, long) = (u32::from_be_bytes(id), u32::from_be_bytes(long) as usize);
        if long > PIECE {
            return Err(ErrorKind::InvalidData.into());
        }
        let mut bytes = vec![0; long];
        from.read_exact(&mut bytes)?;
        let wrong = |_| io::Error::from(ErrorKind::InvalidData);
        Ok(match kind {
            [0] => {
                let one = |[high, low, what]: &[u8; 3]| {
                    let what = if *what == 0 { For::Pages } else { For::SignIns };
                    (u16::from_be_bytes([*high, *low]), what)
                };
                Self::Listens(bytes.as_chunks::<3>().0.iter().map(one).collect())
            }
            [1] => Self::Opens(id, u16::from_be_bytes(bytes.try_into().map_err(wrong)?)),
            [2] => Self::Bytes(id, bytes),
            [3] => Self::Took(id, u32::from_be_bytes(bytes.try_into().map_err(wrong)?)),
            [4] => Self::Ends(id),
            [5] => Self::Gone(id),
            _ => return Err(ErrorKind::InvalidData.into()),
        })
    }
}

/// One connection, on one side of the pipe.
struct Connection {
    stream: TcpStream,
    /// To the thread that writes to the program. `None` is the end.
    comes: Sender<Option<Vec<u8>>>,
    flow: Mutex<Flow>,
    changed: Condvar,
}

#[derive(Default)]
struct Flow {
    /// How much the other side still takes.
    room: usize,
    /// What came and is not written yet.
    waiting: usize,
    is_gone: bool,
}

impl Connection {
    fn flow(&self) -> MutexGuard<'_, Flow> {
        self.flow.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// How much may be sent now. `None` when it is gone.
    fn room(&self) -> Option<usize> {
        let full = |flow: &mut Flow| flow.room == 0 && !flow.is_gone;
        let flow = self.changed.wait_while(self.flow(), full);
        let flow = flow.unwrap_or_else(PoisonError::into_inner);
        (!flow.is_gone).then_some(flow.room)
    }

    /// Takes what came. `false` when the other side sent more than it may.
    fn takes(&self, bytes: Vec<u8>) -> bool {
        let mut flow = self.flow();
        flow.waiting += bytes.len();
        flow.waiting <= ROOM && (self.comes.send(Some(bytes)).is_ok() || flow.is_gone)
    }

    fn goes(&self) {
        self.flow().is_gone = true;
        self.changed.notify_all();
        let _ = self.stream.shutdown(Shutdown::Both);
        let _ = self.comes.send(None);
    }
}

type Connections = HashMap<u32, Arc<Connection>>;

/// One end of the pipe.
struct Pipe {
    to: Mutex<Box<dyn Write + Send>>,
    connections: Mutex<Connections>,
}

impl Pipe {
    fn new(to: impl Write + Send + 'static) -> Arc<Self> {
        Arc::new(Self { to: Mutex::new(Box::new(to)), connections: Mutex::default() })
    }

    fn say(&self, said: &Said) -> io::Result<()> {
        said.write(&mut *self.to.lock().unwrap_or_else(PoisonError::into_inner))
    }

    fn connections(&self) -> MutexGuard<'_, Connections> {
        self.connections.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn connection(&self, id: u32) -> Option<Arc<Connection>> {
        self.connections().get(&id).cloned()
    }

    fn begin(&self, id: u32, stream: TcpStream, room: usize) -> (Arc<Connection>, Incoming) {
        let _ = stream.set_nodelay(true);
        let (comes, incoming) = channel();
        let flow = Mutex::new(Flow { room, ..Flow::default() });
        let connection = Connection { stream, comes, flow, changed: Condvar::new() };
        let connection = Arc::new(connection);
        self.connections().insert(id, Arc::clone(&connection));
        (connection, incoming)
    }

    /// What the other side said about a connection.
    fn hear(&self, said: Said) {
        match said {
            Said::Bytes(id, bytes) => {
                if let Some(connection) = self.connection(id)
                    && !connection.takes(bytes)
                {
                    self.give_up(id, &connection);
                }
            }
            Said::Took(id, count) => {
                if let Some(connection) = self.connection(id) {
                    let mut flow = connection.flow();
                    flow.room = flow.room.saturating_add(count as usize).min(ROOM);
                    connection.changed.notify_all();
                }
            }
            Said::Ends(id) => {
                if let Some(connection) = self.connection(id) {
                    let _ = connection.comes.send(None);
                }
            }
            Said::Gone(id) => {
                if let Some(connection) = self.connection(id) {
                    connection.goes();
                }
            }
            Said::Listens(_) | Said::Opens(..) => {}
        }
    }

    fn give_up(&self, id: u32, connection: &Connection) {
        connection.goes();
        let _ = self.say(&Said::Gone(id));
    }

    /// Carries what a program says to the other side and back, until both
    /// have said everything. `first` was read from it already, and when it
    /// does not go on, the other side hears nothing else.
    fn carry(
        self: &Arc<Self>,
        id: u32,
        connection: &Arc<Connection>,
        incoming: Incoming,
        first: (Vec<u8>, bool),
    ) {
        let (pipe, writes) = (Arc::clone(self), Arc::clone(connection));
        let writer = thread::Builder::new().name("rv-port-writes".to_owned());
        let writer = writer.spawn(move || pipe.write_on(id, &writes, &incoming));
        let sent = writer.is_ok() && self.read_on(id, connection, first).is_some();
        if !sent {
            self.give_up(id, connection);
        }
        if let Ok(writer) = writer {
            let _ = writer.join();
        }
        self.connections().remove(&id);
    }

    /// `None` when the connection broke.
    fn read_on(
        &self,
        id: u32,
        connection: &Connection,
        (mut first, goes_on): (Vec<u8>, bool),
    ) -> Option<()> {
        let mut piece = vec![0; PIECE];
        let mut has_said = first.is_empty();
        loop {
            let room = connection.room()?.min(PIECE);
            let bytes = if first.is_empty() {
                match (&connection.stream).read(piece.get_mut(..room)?) {
                    Ok(count) => piece.get(..count)?.to_vec(),
                    Err(why) if why.kind() == ErrorKind::Interrupted => continue,
                    Err(_) => return None,
                }
            } else {
                let rest = first.split_off(room.min(first.len()));
                std::mem::replace(&mut first, rest)
            };
            if bytes.is_empty() {
                return self.say(&Said::Ends(id)).ok();
            }
            if !goes_on && has_said {
                continue;
            }
            has_said = first.is_empty();
            connection.flow().room -= bytes.len();
            self.say(&Said::Bytes(id, bytes)).ok()?;
        }
    }

    fn write_on(&self, id: u32, connection: &Connection, incoming: &Incoming) {
        while let Ok(Some(bytes)) = incoming.recv() {
            if (&connection.stream).write_all(&bytes).is_err() {
                return self.give_up(id, connection);
            }
            connection.flow().waiting -= bytes.len();
            let count = u32::try_from(bytes.len()).unwrap_or(u32::MAX);
            let _ = self.say(&Said::Took(id, count));
        }
        let _ = connection.stream.shutdown(Shutdown::Write);
    }

    fn is_over(&self) {
        let all: Vec<_> = self.connections().values().cloned().collect();
        all.iter().for_each(|connection| connection.goes());
    }
}

type Incoming = Receiver<Option<Vec<u8>>>;

/// The ports of a box that runs, open on this computer. Dropping it closes
/// them.
#[derive(Debug)]
pub struct Ports {
    child: Child,
    hears: Option<thread::JoinHandle<()>>,
}

impl Ports {
    /// Starts the rv inside with this command, which ends in [`WORD`].
    ///
    /// # Errors
    ///
    /// When it cannot be started.
    pub fn start(mut command: Command) -> io::Result<Self> {
        let mut child = command.stdin(Stdio::piped()).stdout(Stdio::piped()).spawn()?;
        let (Some(to), Some(from)) = (child.stdin.take(), child.stdout.take()) else {
            return Err(ErrorKind::BrokenPipe.into());
        };
        let hears = thread::Builder::new().name("rv-ports".to_owned());
        let hears = hears.spawn(move || outside(from, to))?;
        Ok(Self { child, hears: Some(hears) })
    }
}

impl Drop for Ports {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(hears) = self.hears.take() {
            let _ = hears.join();
        }
    }
}

/// Opens the ports that the box names, until the pipe ends.
fn outside(from: impl Read, to: impl Write + Send + 'static) {
    let pipe = Pipe::new(to);
    let mut from = BufReader::new(from);
    let mut doors: Vec<Door> = Vec::new();
    let is_full = Arc::new(AtomicUsize::new(0));
    while let Ok(said) = Said::read(&mut from) {
        let Said::Listens(mut ports) = said else {
            pipe.hear(said);
            continue;
        };
        ports.retain(|(port, what)| {
            *port >= CHOSEN.start && (*what == For::SignIns || CHOSEN.contains(port))
        });
        ports.sort_by_key(|(port, what)| (*what, *port));
        ports.truncate(MOST_PORTS);
        doors.retain(|door| ports.contains(&(door.port, door.what)) && !has_rival(door.port));
        for (port, what) in ports {
            if !doors.iter().any(|door| door.port == port) {
                doors.extend(Door::open(port, what, &pipe, &is_full));
            }
        }
    }
    drop(doors);
    pipe.is_over();
}

/// A port that is open on this computer.
struct Door {
    port: u16,
    what: For,
    is_shut: Arc<AtomicBool>,
    accepts: Option<thread::JoinHandle<()>>,
}

static LAST: AtomicU32 = AtomicU32::new(0);

impl Door {
    /// `None` when something of this computer has the port. That one stays
    /// what it was, whatever address it listens on.
    fn open(port: u16, what: For, pipe: &Arc<Pipe>, count: &Arc<AtomicUsize>) -> Option<Self> {
        if connect(port).is_ok() {
            return None;
        }
        let door = TcpListener::bind((Ipv4Addr::LOCALHOST, port)).ok()?;
        let is_shut = Arc::new(AtomicBool::new(false));
        let (shut, pipe, count) = (Arc::clone(&is_shut), Arc::clone(pipe), Arc::clone(count));
        let accepts = move || {
            for stream in door.incoming() {
                if shut.load(Ordering::Relaxed) {
                    return;
                }
                let Ok(stream) = stream else {
                    thread::sleep(Duration::from_millis(50));
                    continue;
                };
                if count.fetch_add(1, Ordering::Relaxed) >= MOST_CONNECTIONS {
                    count.fetch_sub(1, Ordering::Relaxed);
                    continue;
                }
                let (pipe, counted) = (Arc::clone(&pipe), Arc::clone(&count));
                let one = thread::Builder::new().name("rv-port".to_owned());
                let one = one.spawn(move || {
                    from_here(&pipe, stream, port, what);
                    counted.fetch_sub(1, Ordering::Relaxed);
                });
                if one.is_err() {
                    count.fetch_sub(1, Ordering::Relaxed);
                }
            }
        };
        let accepts = thread::Builder::new().name("rv-door".to_owned()).spawn(accepts).ok()?;
        Some(Self { port, what, is_shut, accepts: Some(accepts) })
    }
}

impl Drop for Door {
    fn drop(&mut self) {
        self.is_shut.store(true, Ordering::Relaxed);
        // It waits for a connection, so it gets one.
        if TcpStream::connect((Ipv4Addr::LOCALHOST, self.port)).is_ok()
            && let Some(accepts) = self.accepts.take()
        {
            let _ = accepts.join();
        }
    }
}

/// Somebody on this computer connected.
fn from_here(pipe: &Arc<Pipe>, stream: TcpStream, port: u16, what: For) {
    let first = match first_words(&stream) {
        Some((Who::Browser { signs_in }, words)) if signs_in || what == For::Pages => words,
        Some((Who::Browser { .. }, _)) => {
            return sends_away(&stream, "only a sign-in that began there comes back to it");
        }
        Some((Who::Program, _)) => return sends_away(&stream, "only a web browser gets in"),
        Some((Who::Other, _)) | None => return,
    };
    let id = LAST.fetch_add(1, Ordering::Relaxed);
    // There is room once the program inside has answered.
    let (connection, incoming) = pipe.begin(id, stream, 0);
    let _ = pipe.say(&Said::Opens(id, port));
    let goes_on = what == For::Pages;
    let first = if goes_on { first } else { alone(&first) };
    pipe.carry(id, &connection, incoming, (first, goes_on));
}

/// Who connects. Only a web browser gets into a box. A program that looks for
/// a service of this computer, such as a database or a model, would tell the
/// box its password and its text, and take the box's answer for that of the
/// service.
#[derive(Debug, PartialEq, Eq)]
enum Who {
    Browser {
        /// It brings an agent what a sign-in gave.
        signs_in: bool,
    },
    /// It speaks HTTP too, so it can be told.
    Program,
    Other,
}

fn first_words(mut stream: &TcpStream) -> Option<(Who, Vec<u8>)> {
    let mut words = Vec::new();
    let mut piece = [0; 4096];
    loop {
        match stream.read(&mut piece) {
            Ok(0) => return None,
            Ok(count) => words.extend(piece.get(..count)?),
            Err(why) if why.kind() == ErrorKind::Interrupted => {}
            Err(_) => return None,
        }
        if let Some(who) = who(&words) {
            return Some((who, words));
        }
    }
}

/// `None` when it is too short to tell.
fn who(words: &[u8]) -> Option<Who> {
    const VERBS: [&[u8]; 7] =
        [b"GET ", b"HEAD ", b"POST ", b"PUT ", b"PATCH ", b"DELETE ", b"OPTIONS "];
    /// Whoever begins with TLS checks the certificate.
    const TLS: &[u8] = &[0x16, 0x03];
    if words.starts_with(TLS) {
        return Some(Who::Browser { signs_in: false });
    }
    if !VERBS.iter().any(|verb| words.starts_with(verb)) {
        let is_short = |begin: &&[u8]| begin.starts_with(words);
        let may_be = is_short(&TLS) || VERBS.iter().any(is_short);
        return (!may_be).then_some(Who::Other);
    }
    let Some(end) = memchr::memmem::find(words, b"\r\n\r\n") else {
        return (words.len() > MOST_HEAD).then_some(Who::Other);
    };
    // Every browser calls itself that, on every page and socket. Its other
    // names are not enough: `fetch` in Node says `Sec-Fetch-Mode` as well.
    let head = String::from_utf8_lossy(words.get(..end)?);
    let says = |wanted: &str| {
        let mut lines = head.lines().skip(1).filter_map(|line| line.split_once(':'));
        lines.find(|(name, _)| name.eq_ignore_ascii_case(wanted)).map(|(_, value)| value.trim())
    };
    let is_browser = says("user-agent").is_some_and(|who| who.starts_with("Mozilla/"));
    // Any website can have a name that leads to this computer, and ask there
    // behind the person's back. A sign-in is a page that the person sees.
    let is_here = says("host").is_some_and(|host| {
        let host = host.rsplit_once(':').map_or(host, |(host, _)| host);
        ["localhost", "127.0.0.1", "[::1]"].contains(&host)
    });
    let is_seen = says("sec-fetch-mode").is_none_or(|how| how == "navigate")
        && says("sec-fetch-dest").is_none_or(|place| place == "document")
        && says("upgrade").is_none();
    // No page can give itself the origin of another one.
    let is_handed_over = says("origin").is_some_and(|page| HAND_OVER.contains(&page))
        && says("sec-fetch-dest").is_none_or(|place| place == "empty")
        && says("upgrade").is_none();
    let first = head.lines().next().unwrap_or_default();
    let signs_in = is_here
        && (is_seen && signs_in(first)
            || is_handed_over && signs_in(&first.replacen("OPTIONS ", "GET ", 1)));
    Some(if is_browser { Who::Browser { signs_in } } else { Who::Program })
}

/// The sign-in pages that ask the agent's address behind the page. The agents
/// that sign in there answer those two, and nobody else. A browser may ask with
/// `OPTIONS` first whether the page may.
const HAND_OVER: [&str; 2] = ["https://accounts.x.ai", "https://auth.x.ai"];

/// `GET /auth/callback?code=…&state=… HTTP/1.1`, and the page that Codex shows
/// after it.
fn signs_in(line: &str) -> bool {
    let mut words = line.split(' ');
    if words.next() != Some("GET") {
        return false;
    }
    let to = words.next().unwrap_or_default();
    let (path, query) = to.split_once('?').unwrap_or((to, ""));
    let has = |name: &str| {
        query.split('&').any(|part| part.split_once('=').is_some_and(|(is, _)| is == name))
    };
    let is_back = path.split('/').any(|part| part.contains("callback"));
    let is_answer = has("code") || has("error");
    is_answer && (is_back || path == "/" && has("state")) || path == "/success"
}

/// The head of a request, changed so that its answer is the last one. Whoever
/// brings a sign-in back has no more to say to an agent.
fn alone(words: &[u8]) -> Vec<u8> {
    let end = memchr::memmem::find(words, b"\r\n\r\n").unwrap_or(words.len());
    let head = words.get(..end).unwrap_or(words);
    let is_kept = |line: &&[u8]| {
        let name = line.split(|byte| *byte == b':').next().unwrap_or(line);
        !name.eq_ignore_ascii_case(b"connection") && !name.eq_ignore_ascii_case(b"keep-alive")
    };
    let lines =
        head.split(|byte| *byte == b'\n').map(|line| line.strip_suffix(b"\r").unwrap_or(line));
    let mut all: Vec<u8> =
        lines.filter(is_kept).flat_map(|line| [line, b"\r\n"].concat()).collect();
    all.extend(b"Connection: close\r\n\r\n");
    all
}

fn sends_away(mut stream: &TcpStream, why: &str) {
    let why = format!("This port leads into a box of rv, and {why}.\n");
    let answer = format!(
        "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nContent-Length: {}\r\n\
         Connection: close\r\n\r\n{why}",
        why.len()
    );
    let _ = stream.write_all(answer.as_bytes());
    let _ = stream.shutdown(Shutdown::Write);
    // The answer is lost when the connection closes with words unread.
    let _ = stream.set_read_timeout(Some(Duration::from_millis(500)));
    let _ = io::copy(&mut stream.take(16 * 1024 * 1024), &mut io::sink());
}

/// Whether another program of this computer has the port too, beside the door
/// that is open on `127.0.0.1`. It may have come later, and then it keeps it.
fn has_rival(port: u16) -> bool {
    let to = SocketAddr::from((Ipv6Addr::LOCALHOST, port));
    if TcpStream::connect_timeout(&to, TO_CONNECT).is_ok() {
        return true;
    }
    // Only a Mac lets one start on all addresses beside the door. The second
    // look is for a program that rv starts at this moment: it has all that rv
    // has open, until it begins.
    cfg!(target_os = "macos") && !is_free_elsewhere(port) && {
        thread::sleep(Duration::from_millis(100));
        !is_free_elsewhere(port)
    }
}

/// Whether a socket finds a place on all addresses. It listens to nobody.
fn is_free_elsewhere(port: u16) -> bool {
    use rustix::io::{Errno, FdFlags, fcntl_setfd};
    use rustix::net::{AddressFamily, SocketType, bind, socket, sockopt};
    let all = SocketAddr::from((Ipv4Addr::UNSPECIFIED, port));
    let taken = socket(AddressFamily::INET, SocketType::STREAM, None).is_ok_and(|socket| {
        fcntl_setfd(&socket, FdFlags::CLOEXEC).is_ok()
            && sockopt::set_socket_reuseaddr(&socket, true).is_ok()
            && bind(&socket, &all) == Err(Errno::ADDRINUSE)
    });
    !taken
}

/// Many dev servers listen on only one of the two addresses of `localhost`.
fn connect(port: u16) -> io::Result<TcpStream> {
    let to =
        |address: IpAddr| TcpStream::connect_timeout(&SocketAddr::new(address, port), TO_CONNECT);
    to(Ipv4Addr::LOCALHOST.into()).or_else(|_| to(Ipv6Addr::LOCALHOST.into()))
}

/// The side in the box, as root: the agent cannot end it or speak for it.
/// It ends with the pipe.
pub fn inside() {
    let agent = Agent::default();
    serve(io::stdin(), io::stdout(), move || agent.listens(), connect);
}

fn serve(
    from: impl Read,
    to: impl Write + Send + 'static,
    listens: impl Fn() -> Open + Send + 'static,
    connect: impl Fn(u16) -> io::Result<TcpStream> + Clone + Send + 'static,
) {
    let pipe = Pipe::new(to);
    let looks = Arc::clone(&pipe);
    let _ = thread::Builder::new().name("rv-ports".to_owned()).spawn(move || {
        let (mut last, mut looked) = (Vec::new(), 0_u32);
        loop {
            let now = listens();
            looked = looked.wrapping_add(1);
            if (now != last || looked.is_multiple_of(AGAIN))
                && looks.say(&Said::Listens(now.clone())).is_err()
            {
                return;
            }
            last = now;
            thread::sleep(LOOK);
        }
    });
    let mut from = BufReader::new(from);
    while let Ok(said) = Said::read(&mut from) {
        let Said::Opens(id, port) = said else {
            pipe.hear(said);
            continue;
        };
        let (carries, connect) = (Arc::clone(&pipe), connect.clone());
        let one = thread::Builder::new().name("rv-port".to_owned()).spawn(move || {
            let Ok(stream) = connect(port) else {
                let _ = carries.say(&Said::Gone(id));
                return;
            };
            let (connection, incoming) = carries.begin(id, stream, ROOM);
            let _ = carries.say(&Said::Took(id, u32::try_from(ROOM).unwrap_or_default()));
            carries.carry(id, &connection, incoming, (Vec::new(), true));
        });
        if one.is_err() {
            let _ = pipe.say(&Said::Gone(id));
        }
    }
    pipe.is_over();
}

/// The programs of the agent in this box.
#[derive(Default)]
struct Agent {
    /// The sockets of the last look, and what their ports are open for.
    last: Mutex<(Vec<Socket>, Open)>,
}

/// A line of `/proc/net/tcp` about a socket that listens.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Socket {
    port: u16,
    inode: String,
}

impl Agent {
    /// The ports its programs listen on. With its own ones it may steer itself,
    /// so they are nobody's business outside, but it also waits there for its
    /// sign-in. So do programs on the ports that the system gives out.
    fn listens(&self) -> Open {
        let read = |file: &str| std::fs::read_to_string(file).unwrap_or_default();
        let mut sockets = listening(&read("/proc/net/tcp"));
        sockets.extend(listening(&read("/proc/net/tcp6")));
        let mut last = self.last.lock().unwrap_or_else(PoisonError::into_inner);
        if last.0 != sockets {
            let own = own_sockets();
            let what = |socket: &Socket| {
                let is_own = own.contains(&format!("socket:[{}]", socket.inode));
                if is_own || !CHOSEN.contains(&socket.port) { For::SignIns } else { For::Pages }
            };
            // The same port on two addresses may be of two programs.
            let mut ports: Vec<_> = sockets.iter().map(|one| (one.port, what(one))).collect();
            ports.sort_unstable_by_key(|(port, what)| (*port, std::cmp::Reverse(*what)));
            ports.dedup_by_key(|(port, _)| *port);
            *last = (sockets, ports);
        }
        last.1.clone()
    }
}

/// Those of the agent's user.
fn listening(table: &str) -> Vec<Socket> {
    let line = |line: &str| {
        let mut words = line.split_whitespace();
        let (_, port) = words.nth(1)?.rsplit_once(':')?;
        let port = u16::from_str_radix(port, 16).ok()?;
        let state = words.nth(1)?;
        let user = words.nth(3)?;
        let inode = words.nth(1)?.to_owned();
        let fits = state == "0A" && user == "1000" && port >= CHOSEN.start;
        fits.then_some(Socket { port, inode })
    };
    table.lines().skip(1).filter_map(line).collect()
}

/// The sockets of the program that rv started as the agent.
fn own_sockets() -> Vec<String> {
    let read =
        |id: &str, file: &str| std::fs::read(format!("/proc/{id}/{file}")).unwrap_or_default();
    let all = std::fs::read_dir("/proc").into_iter().flatten().flatten();
    let all: Vec<String> = all.filter_map(|entry| entry.file_name().into_string().ok()).collect();
    let is_rv = |id: &String| {
        read(id, "cmdline").split(|byte| *byte == 0).nth(1) == Some(b"box-inside".as_slice())
    };
    let Some(rv) = all.iter().find(|id| is_rv(id)) else { return Vec::new() };
    let is_agent = |id: &&String| {
        let stat = String::from_utf8_lossy(&read(id, "stat")).into_owned();
        // `12 (a name) S 1 …`
        let above = stat.rsplit_once(')').and_then(|(_, rest)| rest.split_whitespace().nth(1));
        above == Some(rv.as_str())
    };
    let files = |id: &String| std::fs::read_dir(format!("/proc/{id}/fd"));
    let files = all.iter().filter(is_agent).filter_map(|id| files(id).ok());
    let names = files.flatten().flatten().filter_map(|file| file.path().read_link().ok());
    names.map(|name| name.to_string_lossy().into_owned()).collect()
}

#[cfg(test)]
mod tests {
    use std::os::unix::net::UnixStream;
    use std::time::Instant;

    use super::*;

    /// A free port of those that people choose.
    fn free() -> u16 {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        loop {
            let next = NEXT.fetch_add(1, Ordering::Relaxed) + std::process::id();
            let port = 20_000 + u16::try_from(next % 10_000).unwrap();
            if TcpListener::bind((Ipv4Addr::LOCALHOST, port)).is_ok() {
                return port;
            }
        }
    }

    /// On a Mac, a program that another test starts may hold a port for a
    /// moment: it has all that this one has open, until it begins.
    fn soon<T>(mut opens: impl FnMut() -> Option<T>) -> Option<T> {
        let tries = if cfg!(target_os = "macos") { 100 } else { 1 };
        (0..tries).find_map(|at| {
            if at > 0 {
                thread::sleep(Duration::from_millis(20));
            }
            opens()
        })
    }

    /// Both sides, over sockets in place of a box. What is port `.0` of the
    /// box is a server on another one here.
    struct World {
        port: u16,
        listens: Arc<Mutex<Open>>,
        pipe: UnixStream,
        outside: Option<thread::JoinHandle<()>>,
    }

    impl World {
        fn new(server: SocketAddr) -> Self {
            Self::with(server, For::Pages)
        }

        fn with(server: SocketAddr, what: For) -> Self {
            let port = free();
            let others = [(80, For::SignIns), (40_000, For::Pages)];
            let listens = Arc::new(Mutex::new([vec![(port, what)], others.to_vec()].concat()));
            let (here, there) = UnixStream::pair().unwrap();
            let (from, to, now) = (there.try_clone().unwrap(), there, Arc::clone(&listens));
            thread::spawn(move || {
                serve(
                    from,
                    to,
                    move || now.lock().unwrap().clone(),
                    move |asked| {
                        assert_eq!(asked, port);
                        TcpStream::connect(server)
                    },
                );
            });
            let (from, to) = (here.try_clone().unwrap(), here.try_clone().unwrap());
            let outside = Some(thread::spawn(move || outside(from, to)));
            let world = Self { port, listens, pipe: here, outside };
            assert!(world.until(true));
            world
        }

        fn connect(&self) -> io::Result<TcpStream> {
            TcpStream::connect((Ipv4Addr::LOCALHOST, self.port))
        }

        fn until(&self, is_open: bool) -> bool {
            let start = Instant::now();
            while start.elapsed() < Duration::from_secs(20) {
                if self.connect().is_ok() == is_open {
                    return true;
                }
                thread::sleep(Duration::from_millis(10));
            }
            false
        }

        fn says(&self, words: &[u8]) -> Vec<u8> {
            let mut stream = self.connect().unwrap();
            stream.write_all(words).unwrap();
            stream.shutdown(Shutdown::Write).unwrap();
            let mut answer = Vec::new();
            let _ = stream.read_to_end(&mut answer);
            answer
        }
    }

    impl Drop for World {
        fn drop(&mut self) {
            let _ = self.pipe.shutdown(Shutdown::Both);
            let _ = self.outside.take().unwrap().join();
        }
    }

    /// A server that does this with each connection.
    fn server(does: impl Fn(TcpStream) + Clone + Send + 'static) -> SocketAddr {
        let door = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let address = door.local_addr().unwrap();
        thread::spawn(move || {
            for stream in door.incoming().flatten() {
                let does = does.clone();
                thread::spawn(move || does(stream));
            }
        });
        address
    }

    /// As a browser asks for a page.
    fn asks(verb: &str) -> Vec<u8> {
        format!(
            "{verb} / HTTP/1.1\r\nHost: localhost\r\nUser-Agent: Mozilla/5.0 (Macintosh)\r\n\r\n"
        )
        .into_bytes()
    }

    fn echo(mut stream: TcpStream) {
        let mut from = stream.try_clone().unwrap();
        let _ = io::copy(&mut from, &mut stream);
        let _ = stream.shutdown(Shutdown::Write);
    }

    #[test]
    fn a_page_goes_there_and_back_whole() {
        let world = World::new(server(echo));
        // More than fits on the way at once.
        let mut long = asks("POST");
        long.extend((0..3_000_000_u32).map(|at| (at % 251) as u8));
        thread::scope(|scope| {
            for part in 1..=8 {
                let (world, words) = (&world, &long[..long.len() / part]);
                scope.spawn(move || {
                    let mut stream = world.connect().unwrap();
                    let mut from = stream.try_clone().unwrap();
                    let reads = scope.spawn(move || {
                        let mut all = Vec::new();
                        from.read_to_end(&mut all).unwrap();
                        all
                    });
                    stream.write_all(words).unwrap();
                    stream.shutdown(Shutdown::Write).unwrap();
                    assert!(reads.join().unwrap() == words, "part {part}");
                });
            }
        });
    }

    #[test]
    fn one_that_reads_nothing_stops_nobody_else() {
        let world = World::new(server(|mut stream| {
            let mut asked = [0; 100];
            let count = stream.read(&mut asked).unwrap();
            if asked[..count].starts_with(b"GET /") {
                let _ = stream.write_all(&vec![7; 20_000_000]);
            } else {
                let _ = stream.write_all(b"here");
            }
        }));
        let mut slow = world.connect().unwrap();
        slow.write_all(&asks("GET")).unwrap();
        thread::sleep(Duration::from_millis(100));
        assert_eq!(world.says(&asks("HEAD")), b"here");
        let mut all = Vec::new();
        slow.read_to_end(&mut all).unwrap();
        assert_eq!(all.len(), 20_000_000);
    }

    #[test]
    fn only_a_web_browser_gets_in() {
        let world = World::new(server(echo));
        let page = asks("GET");
        assert_eq!(world.says(&page), page);
        // Postgres asks for TLS, Redis says a password.
        assert_eq!(world.says(&[0, 0, 0, 8, 4, 210, 22, 47]), b"");
        assert_eq!(world.says(b"AUTH secret\r\n"), b"");
        // Every program that looks for a model speaks HTTP.
        for of_whom in
            ["User-Agent: curl/8.7.1", "user-agent: node\r\nsec-fetch-mode: cors", "A: b"]
        {
            let mut asks = format!("POST /api/chat HTTP/1.1\r\n{of_whom}\r\n\r\n").into_bytes();
            asks.extend(vec![b'x'; 100_000]);
            let answer = String::from_utf8(world.says(&asks)).unwrap();
            assert!(answer.starts_with("HTTP/1.1 403 "), "{of_whom} {answer}");
            assert!(answer.ends_with("only a web browser gets in.\n"), "{of_whom} {answer}");
        }
    }

    #[test]
    fn a_sign_in_comes_back_to_the_agent_and_nothing_else_does() {
        let world = World::with(server(echo), For::SignIns);
        let get = |to: &str, host: &str| {
            format!(
                "GET {to} HTTP/1.1\r\nHost: {host}\r\nConnection: keep-alive\r\n\
                 User-Agent: Mozilla/5.0\r\n\r\n"
            )
        };
        let says = |words: String| String::from_utf8(world.says(words.as_bytes())).unwrap();
        for to in [
            "/auth/callback?code=a&scope=b+c&state=d",
            "/?state=d&code=a",
            "/oauth/callback/5b3e?code=a",
            "/oauth2callback?error=access_denied&state=d",
            "/success?plan=a",
            "/success",
        ] {
            // What comes after it on the same connection stays outside.
            let more = "POST /session HTTP/1.1\r\n\r\n";
            let answer = says(get(to, "localhost:1455") + more);
            let one = format!(
                "GET {to} HTTP/1.1\r\nHost: localhost:1455\r\nUser-Agent: Mozilla/5.0\r\n\
                 Connection: close\r\n\r\n"
            );
            assert_eq!(answer, one);
        }
        for (to, host) in [
            ("/", "localhost"),
            ("/session?coded=a&stated=d", "localhost"),
            ("/event?code=a", "localhost"),
            ("/?code=a", "localhost"),
            ("/session/steer?code=a&state=d", "localhost"),
            ("/callback?code=a&state=d", "evil.example"),
            ("/callback?code=a&state=d", "localhost.evil.example:4096"),
        ] {
            assert!(says(get(to, host)).starts_with("HTTP/1.1 403 "), "{to} {host}");
        }
        let with = |more: &str| {
            let back = get("/callback?code=a&state=d", "localhost");
            says(back.replace("\r\n\r\n", &format!("\r\n{more}\r\n\r\n")))
        };
        let seen = "Sec-Fetch-Mode: navigate\r\nSec-Fetch-Dest:";
        assert!(with(&format!("{seen} document")).starts_with("GET /callback"));
        for hidden in [
            "Sec-Fetch-Mode: cors",
            &format!("{seen} iframe"),
            &format!("{seen} object"),
            "Upgrade: websocket",
        ] {
            assert!(with(hidden).starts_with("HTTP/1.1 403 "), "{hidden}");
        }
        let post = get("/callback?code=a&state=d", "localhost").replace("GET", "POST");
        assert!(says(post).starts_with("HTTP/1.1 403 "));
    }

    #[test]
    fn a_sign_in_page_may_hand_it_over_itself() {
        let world = World::with(server(echo), For::SignIns);
        let asks = |verb: &str, to: &str, host: &str, more: &str| {
            let words = format!(
                "{verb} {to} HTTP/1.1\r\nHost: {host}\r\nUser-Agent: Mozilla/5.0\r\n\
                 Sec-Fetch-Mode: cors\r\n{more}\r\n\r\n"
            );
            let answer = String::from_utf8(world.says(words.as_bytes())).unwrap();
            !answer.starts_with("HTTP/1.1 403 ")
        };
        let (back, here) = ("/callback?code=a&state=d", "127.0.0.1:56121");
        let page = "Origin: https://accounts.x.ai\r\nSec-Fetch-Dest: empty";
        assert!(asks("GET", back, here, page));
        assert!(asks("OPTIONS", back, here, page));
        assert!(asks("GET", back, here, "Origin: https://auth.x.ai"));
        for (verb, to, host, more) in [
            ("POST", back, here, page),
            ("GET", "/session", here, page),
            ("OPTIONS", "/session", here, page),
            ("GET", back, "evil.example", page),
            ("GET", back, here, "Origin: https://evil.example"),
            ("GET", back, here, "Origin: https://accounts.x.ai.evil.example"),
            ("GET", back, here, "Origin: http://accounts.x.ai"),
            ("GET", back, here, "Referer: https://accounts.x.ai"),
            ("GET", back, here, "Origin: https://accounts.x.ai\r\nSec-Fetch-Dest: iframe"),
            ("GET", back, here, "Origin: https://accounts.x.ai\r\nUpgrade: websocket"),
        ] {
            assert!(!asks(verb, to, host, more), "{verb} {to} {host} {more}");
        }
    }

    #[test]
    fn a_browser_is_known_as_soon_as_it_said_who_it_is() {
        let page = asks("OPTIONS");
        for end in 0..page.len() {
            assert_eq!(who(&page[..end]), None, "{end}");
        }
        assert_eq!(who(&page), Some(Who::Browser { signs_in: false }));
        assert_eq!(who(&[0x16]), None);
        assert_eq!(who(&[0x16, 0x03, 0x01]), Some(Who::Browser { signs_in: false }));
        assert_eq!(who(b"PRI * HTTP/2.0\r\n\r\n"), Some(Who::Other));
        assert_eq!(
            who(b"GET / HTTP/1.1\r\nX: User-Agent: Mozilla/5.0\r\n\r\n"),
            Some(Who::Program)
        );
        let mut long = b"GET / HTTP/1.1\r\nCookie: ".to_vec();
        long.resize(MOST_HEAD, b'c');
        assert_eq!(who(&long), None);
        long.push(b'c');
        assert_eq!(who(&long), Some(Who::Other));
    }

    /// A server of the person's that starts after the one in the box.
    #[test]
    fn a_later_server_of_this_computer_gets_its_port_back() {
        for address in ["0.0.0.0", "::1", "::"] {
            let port = free();
            let pipe = Pipe::new(io::sink());
            let door = soon(|| Door::open(port, For::Pages, &pipe, &Arc::default())).unwrap();
            assert!(!has_rival(port), "{address}");
            // Linux lets nobody else have it, on most addresses.
            let own = soon(|| TcpListener::bind((address, port)).ok());
            assert!(own.is_some() || cfg!(target_os = "linux"), "{address}");
            assert_eq!(has_rival(port), own.is_some(), "{address}");
            if own.is_some() {
                drop(door);
                assert!(
                    Door::open(port, For::Pages, &pipe, &Arc::default()).is_none(),
                    "{address}"
                );
            }
        }
    }

    #[test]
    fn a_port_closes_with_its_server_and_with_the_box() {
        let world = World::new(server(echo));
        world.listens.lock().unwrap().clear();
        assert!(world.until(false));
        world.listens.lock().unwrap().push((world.port, For::Pages));
        assert!(world.until(true));
        let mut open = world.connect().unwrap();
        let page = asks("GET");
        open.write_all(&page).unwrap();
        let mut answer = vec![0; page.len()];
        open.read_exact(&mut answer).unwrap();
        let port = world.port;
        drop(world);
        assert_eq!(open.read(&mut answer).unwrap_or_default(), 0);
        assert!(TcpStream::connect((Ipv4Addr::LOCALHOST, port)).is_err());
    }

    #[test]
    fn a_port_of_this_computer_stays_its_own() {
        for address in ["127.0.0.1", "0.0.0.0", "::1", "::"] {
            let port = free();
            let Ok(_own) = TcpListener::bind((address, port)) else { continue };
            let pipe = Pipe::new(io::sink());
            assert!(Door::open(port, For::Pages, &pipe, &Arc::default()).is_none(), "{address}");
        }
    }

    #[test]
    fn a_box_that_talks_nonsense_is_not_heard() {
        assert!(Said::read(&mut [9, 0, 0, 0, 0, 0, 0, 0, 0].as_slice()).is_err());
        assert!(Said::read(&mut [2, 0, 0, 0, 0, 255, 0, 0, 0].as_slice()).is_err());
        let (here, mut there) = UnixStream::pair().unwrap();
        let address = server(echo);
        let pipe = Pipe::new(here);
        let (connection, _incoming) = pipe.begin(7, TcpStream::connect(address).unwrap(), 0);
        // More than it may, with nobody to take it.
        for _ in 0..=ROOM / PIECE {
            pipe.hear(Said::Bytes(7, vec![0; PIECE]));
        }
        assert!(connection.flow().is_gone);
        assert_eq!(Said::read(&mut there).unwrap(), Said::Gone(7));
        pipe.hear(Said::Took(8, 1));
    }

    #[test]
    fn the_ports_of_the_agents_programs_are_read() {
        let table = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
   0: 0100007F:1435 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 5001 1 0 100 0 0 10 0
   1: 0100007F:1436 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 5002 1 0 100 0 0 10 0
   2: 0100007F:0050 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 5003 1 0 100 0 0 10 0
   3: 0100007F:9C40 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 5004 1 0 100 0 0 10 0
   4: 0100007F:0BB8 0100007F:1435 01 00000000:00000000 00:00000000 00000000  1000        0 5005 1 0 100 0 0 10 0
   5: 00000000000000000000000001000000:0BB8 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 5006 1 0
";
        let found: Vec<_> = listening(table).into_iter().map(|s| (s.port, s.inode)).collect();
        let of = |port: u16, inode: &str| (port, inode.to_owned());
        assert_eq!(found, [of(5173, "5001"), of(40_000, "5004"), of(3000, "5006")]);
    }
}
