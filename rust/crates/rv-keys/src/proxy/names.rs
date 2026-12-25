//! Names, for a box that may ask nobody else for them.
//!
//! A name is enough to carry a key out: whoever answers for
//! `sk-live-….evil.test` has read it. So a box asks rv, and rv answers every
//! name with an address it makes up, without asking anybody. Only when the
//! box connects to such an address does rv look the name up, and then the
//! connection is one that rv sees.

use std::collections::HashMap;
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use tokio::io::{AsyncReadExt as _, AsyncWriteExt as _};
use tokio::net::{TcpListener, TcpStream, UdpSocket};
use tokio::time::timeout;

use super::Room;

/// Made-up addresses count up from here. 198.18.0.0/15 is set aside for
/// tests of network devices, so nothing on the internet has one.
const FIRST: u32 = Ipv4Addr::new(198, 18, 0, 1).to_bits();

/// The most names one box may ask for. A program that asks for more is
/// broken, or is using the names to say something.
const MOST: usize = 50_000;

/// How long a program may take over a question it sends in pieces.
const PATIENCE: Duration = Duration::from_secs(10);

/// The names one box asked for, and the address it got for each.
#[derive(Default)]
pub(super) struct Names {
    given: Mutex<Given>,
    /// Those that lead to rv itself.
    rooms: HashMap<String, Room>,
}

#[derive(Default)]
struct Given {
    numbers: HashMap<String, u32>,
    names: Vec<String>,
}

impl Names {
    pub(super) fn new(rooms: HashMap<String, Room>) -> Self {
        Self { given: Mutex::default(), rooms }
    }

    /// Who answers at a name, when it is rv.
    pub(super) fn room(&self, name: &str) -> Option<&Room> {
        self.rooms.get(name)
    }

    /// The address for a name. `None` when the box has asked for too many.
    fn give(&self, name: &str) -> Option<Ipv4Addr> {
        let mut given = self.given.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(number) = given.numbers.get(name) {
            return Some(Ipv4Addr::from_bits(FIRST + number));
        }
        let number = u32::try_from(given.names.len()).ok().filter(|_| given.names.len() < MOST)?;
        given.numbers.insert(name.to_owned(), number);
        given.names.push(name.to_owned());
        Some(Ipv4Addr::from_bits(FIRST + number))
    }

    /// The place a box means by `198.18.0.7:443`. Any other place is itself.
    pub(super) fn meant(&self, wanted: &str) -> String {
        let name = wanted.parse::<SocketAddr>().ok().and_then(|address| {
            let IpAddr::V4(ip) = address.ip() else { return None };
            let number = usize::try_from(ip.to_bits().checked_sub(FIRST)?).ok()?;
            let given = self.given.lock().unwrap_or_else(PoisonError::into_inner);
            Some(format!("{}:{}", given.names.get(number)?, address.port()))
        });
        name.unwrap_or_else(|| wanted.to_owned())
    }
}

/// A free port that answers over UDP and TCP alike.
pub(super) fn listen() -> io::Result<(std::net::UdpSocket, std::net::TcpListener)> {
    let mut last = io::Error::from(io::ErrorKind::AddrInUse);
    for _ in 0..20 {
        let udp = std::net::UdpSocket::bind((Ipv4Addr::LOCALHOST, 0))?;
        match std::net::TcpListener::bind(udp.local_addr()?) {
            Ok(tcp) => {
                udp.set_nonblocking(true)?;
                tcp.set_nonblocking(true)?;
                return Ok((udp, tcp));
            }
            Err(why) => last = why,
        }
    }
    Err(last)
}

/// Answers until it is dropped.
pub(super) async fn serve(
    (udp, tcp): (std::net::UdpSocket, std::net::TcpListener),
    names: &Names,
) -> io::Result<()> {
    let (udp, tcp) = (UdpSocket::from_std(udp)?, TcpListener::from_std(tcp)?);
    let mut buffer = [0_u8; 2048];
    loop {
        tokio::select! {
            asked = udp.recv_from(&mut buffer) => {
                let Ok((length, from)) = asked else { continue };
                if let Some(said) = answer(buffer.get(..length).unwrap_or(&[]), names) {
                    let _ = udp.send_to(&said, from).await;
                }
            }
            asked = tcp.accept() => {
                let Ok((stream, _)) = asked else { continue };
                // One question at a time: `msb` is the only one who asks.
                let _ = timeout(PATIENCE, over_tcp(stream, names)).await;
            }
        }
    }
}

async fn over_tcp(mut stream: TcpStream, names: &Names) -> io::Result<()> {
    let length = stream.read_u16().await?;
    let mut question = vec![0; usize::from(length)];
    stream.read_exact(&mut question).await?;
    if let Some(said) = answer(&question, names) {
        stream.write_u16(u16::try_from(said.len()).unwrap_or(0)).await?;
        stream.write_all(&said).await?;
    }
    stream.shutdown().await
}

const ADDRESS: u16 = 1;
const INTERNET: u16 = 1;

const FINE: u8 = 0;
const FAILED: u8 = 2;
const NO_SUCH_NAME: u8 = 3;
const NOT_ANSWERED: u8 = 4;

/// The answer to one question (RFC 1035). `None` for what is no question.
fn answer(question: &[u8], names: &Names) -> Option<Vec<u8>> {
    let head = question.first_chunk::<12>()?;
    let [id_a, id_b, flags, _, count_a, count_b, ..] = *head;
    let is_answer = flags & 0x80 != 0;
    if is_answer || (count_a, count_b) != (0, 1) {
        return None;
    }
    let (name, kind, end) = asked(question)?;
    let is_plain = flags & 0x78 == 0;
    let (code, address) = match name {
        _ if !is_plain => (NOT_ANSWERED, None),
        Some(name) if is_public_name(&name) || names.rooms.contains_key(&name) => {
            match (kind, names.give(&name)) {
                ((ADDRESS, INTERNET), Some(address)) => (FINE, Some(address)),
                (_, Some(_)) => (FINE, None),
                (_, None) => (FAILED, None),
            }
        }
        _ => (NO_SUCH_NAME, None),
    };
    let mut said = vec![id_a, id_b, flags | 0x80, 0x80 | code, 0, 1, 0, 0, 0, 0, 0, 0];
    said.extend(question.get(12..end)?);
    if let (Some(address), Some(count)) = (address, said.get_mut(7)) {
        *count = 1;
        // The name again, by its place; an address; good for a minute.
        said.extend([0xc0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4]);
        said.extend(address.octets());
    }
    Some(said)
}

type Kind = (u16, u16);

/// The name asked for, the kind of answer wanted, and where the question
/// ends. A name with odd bytes in it is `None`.
fn asked(question: &[u8]) -> Option<(Option<String>, Kind, usize)> {
    let mut at = 12;
    let mut name = String::new();
    let mut is_odd = false;
    loop {
        let length = usize::from(*question.get(at)?);
        at += 1;
        if length == 0 {
            break;
        }
        // More than 63 is not a length but a pointer, which a question has
        // no use for.
        let label = question.get(at..at + length).filter(|_| length < 64)?;
        at += length;
        is_odd |= !label.iter().all(|b| b.is_ascii_alphanumeric() || b"-_".contains(b));
        if !name.is_empty() {
            name.push('.');
        }
        name.push_str(&String::from_utf8_lossy(label).to_ascii_lowercase());
    }
    let &[kind_a, kind_b, class_a, class_b] = question.get(at..)?.first_chunk::<4>()?;
    let kind = (u16::from_be_bytes([kind_a, kind_b]), u16::from_be_bytes([class_a, class_b]));
    Some(((!is_odd && name.len() < 254).then_some(name), kind, at + 4))
}

/// Whether somebody on the internet could answer for it. Names of the
/// person's own network are not the box's business.
fn is_public_name(name: &str) -> bool {
    let Some((_, last)) = name.rsplit_once('.') else { return false };
    let own = ["local", "localhost", "internal", "lan", "home", "arpa", "onion"];
    !own.contains(&last) && !last.bytes().all(|b| b.is_ascii_digit())
}

/// Whether an address is on the internet, and not in this computer, its
/// network, or a cloud's own services.
pub(super) fn is_public(address: IpAddr) -> bool {
    match address {
        IpAddr::V4(ip) => is_public_v4(ip),
        IpAddr::V6(ip) => is_public_v6(ip),
    }
}

/// Whether an address is this computer's own, or in its own IPv6 network.
/// Such a one looks like any other on the internet, and at home every
/// computer has one. Asks the system which way it would go; nothing is sent.
pub(super) fn is_ours(address: IpAddr) -> bool {
    let any = if address.is_ipv4() {
        IpAddr::V4(Ipv4Addr::UNSPECIFIED)
    } else {
        IpAddr::V6(Ipv6Addr::UNSPECIFIED)
    };
    let own = std::net::UdpSocket::bind((any, 0))
        .and_then(|socket| socket.connect((address, 443)).and_then(|()| socket.local_addr()));
    own.is_ok_and(|own| is_same_network(own.ip(), address))
}

fn is_same_network(own: IpAddr, address: IpAddr) -> bool {
    match (own, address) {
        (IpAddr::V6(own), IpAddr::V6(ip)) => own.to_bits() >> 64 == ip.to_bits() >> 64,
        (own, ip) => own == ip,
    }
}

fn is_public_v4(ip: Ipv4Addr) -> bool {
    let [a, b, c, _] = ip.octets();
    !(a == 0
        || a >= 224
        || ip.is_private()
        || ip.is_loopback()
        || ip.is_link_local()
        || ip.is_documentation()
        || (a == 100 && b & 0xc0 == 64)
        || (a == 198 && b & 0xfe == 18)
        || (a, b, c) == (192, 0, 0))
}

fn is_public_v6(ip: Ipv6Addr) -> bool {
    let [a, b, c, d, e, f, ..] = ip.segments();
    let last = Ipv4Addr::from_bits(u32::try_from(ip.to_bits() & 0xffff_ffff).unwrap_or(0));
    if [a, b, c, d, e] == [0; 5] {
        // `::ffff:10.0.0.1` is 10.0.0.1, and `::1` is this computer.
        return f == 0xffff && is_public_v4(last);
    }
    if [a, b, c, d, e, f] == [0x64, 0xff9b, 0, 0, 0, 0] {
        return is_public_v4(last);
    }
    if a == 0x2002 {
        let [high, low] = b.to_be_bytes();
        let [third, fourth] = c.to_be_bytes();
        return is_public_v4(Ipv4Addr::new(high, low, third, fourth));
    }
    // Everything given out so far starts with 2 or 3.
    a & 0xe000 == 0x2000 && !(a == 0x2001 && b == 0xdb8)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn question(name: &str, kind: u8) -> Vec<u8> {
        let mut text = vec![7, 9, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0];
        for label in name.split('.') {
            text.push(u8::try_from(label.len()).unwrap());
            text.extend(label.as_bytes());
        }
        text.extend([0, 0, kind, 0, 1]);
        text
    }

    fn code(said: &[u8]) -> u8 {
        said[3] & 0xf
    }

    #[test]
    fn a_name_gets_one_address_and_nobody_is_asked() {
        let names = Names::default();
        let said = answer(&question("Example.com", 1), &names).unwrap();
        assert_eq!((&said[..2], said[2], code(&said), said[7]), (&[7, 9][..], 0x81, FINE, 1));
        assert_eq!(said[12..29], question("Example.com", 1)[12..29], "asked and answered alike");
        assert!(said.ends_with(&[198, 18, 0, 1]));
        assert!(answer(&question("a.test", 1), &names).unwrap().ends_with(&[198, 18, 0, 2]));
        assert!(answer(&question("example.com", 1), &names).unwrap().ends_with(&[198, 18, 0, 1]));
        assert_eq!(names.meant("198.18.0.1:443"), "example.com:443");
        for unknown in ["198.18.0.9:443", "198.17.255.255:1", "1.1.1.1:443", "[::1]:1", "a.b:1"] {
            assert_eq!(names.meant(unknown), unknown);
        }
    }

    #[test]
    fn only_addresses_are_told() {
        let names = Names::default();
        // AAAA, TXT, and the record that can hide a name in a greeting.
        for kind in [28, 16, 65] {
            let said = answer(&question("example.com", kind), &names).unwrap();
            assert_eq!((code(&said), said[7]), (FINE, 0));
        }
    }

    #[test]
    fn names_of_the_persons_network_are_unknown() {
        let names = Names::default();
        for name in ["router", "nas.local", "db.internal", "1.0.0.127.in-addr.arpa", "10.0.0.1"] {
            assert_eq!(code(&answer(&question(name, 1), &names).unwrap()), NO_SUCH_NAME, "{name}");
        }
        let odd = answer(&question("a b.com", 1), &names).unwrap();
        assert_eq!(code(&odd), NO_SUCH_NAME);
    }

    #[test]
    fn too_many_names_get_no_more_answers() {
        let names = Names::default();
        for number in 0..MOST {
            assert!(names.give(&format!("{number}.evil.test")).is_some());
        }
        assert_eq!(code(&answer(&question("one.more.test", 1), &names).unwrap()), FAILED);
        assert!(names.give("0.evil.test").is_some(), "a known one still works");
    }

    #[test]
    fn broken_questions_do_no_harm() {
        let names = Names::default();
        let whole = question("example.com", 1);
        for end in 0..whole.len() {
            assert_eq!(answer(&whole[..end], &names), None, "{end}");
        }
        let mut pointer = whole.clone();
        pointer[12] = 0xc0;
        assert_eq!(answer(&pointer, &names), None);
        let mut said = whole.clone();
        said[2] |= 0x80;
        assert_eq!(answer(&said, &names), None);
        for at in 0..whole.len() {
            for byte in 0..=255 {
                let mut broken = whole.clone();
                broken[at] = byte;
                let _ = answer(&broken, &names);
            }
        }
    }

    /// The address this computer sends from is its own, whatever it looks
    /// like.
    #[test]
    fn this_computers_own_address_is_ours() {
        let socket = std::net::UdpSocket::bind("0.0.0.0:0").unwrap();
        let own = socket.connect("1.1.1.1:443").and_then(|()| socket.local_addr());
        for address in own.map(|own| own.ip()).into_iter().chain([Ipv4Addr::LOCALHOST.into()]) {
            assert!(is_ours(address), "{address}");
        }
        assert!(!is_ours("1.1.1.1".parse().unwrap()));
        let same = |a: &str, b: &str| is_same_network(a.parse().unwrap(), b.parse().unwrap());
        assert!(same("2003:e1:2:3:aaaa::1", "2003:e1:2:3::1"), "a neighbour at home");
        assert!(!same("2003:e1:2:3::1", "2003:e1:2:4::1"));
        assert!(!same("203.0.114.7", "203.0.114.8"));
    }

    #[test]
    fn a_persons_own_network_is_not_public() {
        for address in [
            "127.0.0.1",
            "10.1.2.3",
            "172.16.0.1",
            "192.168.1.1",
            "169.254.169.254",
            "100.64.0.1",
            "198.18.0.1",
            "0.0.0.0",
            "224.0.0.1",
            "255.255.255.255",
            "::1",
            "::",
            "fe80::1",
            "fd00::1",
            "ff02::1",
            "::ffff:192.168.1.1",
            "64:ff9b::7f00:1",
            "2002:c0a8:101::1",
            "2001:db8::1",
        ] {
            assert!(!is_public(address.parse().unwrap()), "{address}");
        }
        for address in ["1.1.1.1", "172.32.0.1", "100.128.0.1", "2606:4700::1", "::ffff:1.1.1.1"] {
            assert!(is_public(address.parse().unwrap()), "{address}");
        }
    }
}
