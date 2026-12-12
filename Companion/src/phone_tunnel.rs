//! The Wi-Fi link to the iPhone ("Let my PC browse over Wi-Fi").
//!
//! NewExplorer's own server on the iPhone listens only on the iPhone's loopback, which the PC reaches
//! through the USB cable. Over Wi-Fi the iPhone dials out instead: it opens a few HTTPS connections
//! to this Companion (`POST /_nx/v1/phone-tunnel`, with the usual token, TLS pinned to this PC's
//! certificate) and leaves them waiting here. When the dashboard needs the iPhone, it takes one
//! waiting connection: the PC sends `G`, the iPhone connects to its own server and answers `K`, and
//! from then on the bytes pass through unchanged, exactly as they would over the cable.
//!
//! A TLS connection can't leave the thread that accepted it, so that thread keeps it and passes the
//! bytes to and from a local socket pair; the dashboard gets the other end as an ordinary stream.

use std::collections::HashMap;
use std::io::{self, Read, Write};
use std::net::{IpAddr, Shutdown, TcpListener, TcpStream};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, SyncSender};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use crate::tls::Conn;

/// A waiting connection is closed after this long unused; the iPhone opens a fresh one.
pub(crate) const IDLE_LIMIT: Duration = Duration::from_secs(50);
/// How long the iPhone has to answer `G` with `K`.
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(4);
/// An iPhone still counts as connected this long after its last connection closed, so the
/// dashboard doesn't flicker while it replaces one.
const PRESENT_GRACE: Duration = Duration::from_secs(12);
/// Most waiting connections kept for one iPhone; extra ones are refused.
pub(crate) const MAX_IDLE_PER_PHONE: usize = 10;
/// When every waiting connection is in use, how long `open` waits for the iPhone to send a new
/// one before giving up, so a burst of requests (like a page of photo thumbnails) doesn't fail.
pub(crate) const OPEN_WAIT: Duration = Duration::from_secs(6);

pub type SharedPhoneTunnels = Arc<PhoneTunnels>;

/// Who is on the other end of a tunnel, from the request's `X-NX-Phone-*` headers.
#[derive(Clone, Debug, Default)]
pub struct PhoneInfo {
    pub id: String,
    pub name: String,
    pub version: String,
}

type Reply = SyncSender<Option<TcpStream>>;

struct Waiting {
    tunnel: u64,
    phone: String,
    ask: SyncSender<Reply>,
}

struct Phone {
    name: String,
    version: String,
    idle: usize,
    busy: usize,
    last_seen: Instant,
}

#[derive(Default)]
struct Inner {
    waiting: Vec<Waiting>,
    phones: HashMap<String, Phone>,
    next_tunnel: u64,
}

#[derive(Default)]
pub struct PhoneTunnels {
    inner: Mutex<Inner>,
    /// Signalled whenever the iPhone sends a new waiting connection.
    arrived: Condvar,
    /// Devices on Wi-Fi that browsed this PC (NewExplorer's Browse PC), by address, with the time
    /// of their last request, so the dashboard can show that the iPhone is connected.
    visitors: Mutex<HashMap<IpAddr, Instant>>,
}

/// How long after its last request a device still shows as browsing this PC over Wi-Fi.
/// NewExplorer sends a small request about every 15 seconds while it shows this PC, so this covers
/// two missed ones and the label goes away soon after the iPhone stops browsing or locks.
pub(crate) const VISITOR_GRACE: Duration = Duration::from_secs(40);

/// An iPhone that can be reached over Wi-Fi now.
#[derive(Clone, Debug, PartialEq)]
pub struct PresentPhone {
    pub name: String,
    pub version: String,
}

impl PhoneTunnels {
    pub fn new() -> SharedPhoneTunnels {
        Arc::new(Self::default())
    }

    /// Notes an accepted request from another device on the network.
    pub fn visited(&self, ip: IpAddr) {
        let mut visitors = self.visitors.lock().unwrap();
        visitors.retain(|_, seen| seen.elapsed() < VISITOR_GRACE);
        visitors.insert(ip, Instant::now());
    }

    /// The devices that browsed this PC over Wi-Fi in the last moments, most recent first.
    pub fn recent_visitors(&self) -> Vec<IpAddr> {
        let visitors = self.visitors.lock().unwrap();
        let mut recent: Vec<(IpAddr, Instant)> = visitors
            .iter()
            .filter(|(_, seen)| seen.elapsed() < VISITOR_GRACE)
            .map(|(ip, seen)| (*ip, *seen))
            .collect();
        recent.sort_by(|a, b| b.1.cmp(&a.1));
        recent.into_iter().map(|(ip, _)| ip).collect()
    }

    /// The iPhone to use over Wi-Fi: the one seen most recently that still has a connection here.
    pub fn present_phone(&self) -> Option<PresentPhone> {
        let inner = self.inner.lock().unwrap();
        inner
            .phones
            .values()
            .filter(|p| p.idle > 0 || p.busy > 0 || p.last_seen.elapsed() < PRESENT_GRACE)
            .max_by_key(|p| p.last_seen)
            .map(|p| PresentPhone { name: p.name.clone(), version: p.version.clone() })
    }

    /// How many iPhones are connected over Wi-Fi.
    pub fn present_count(&self) -> usize {
        let inner = self.inner.lock().unwrap();
        inner
            .phones
            .values()
            .filter(|p| p.idle > 0 || p.busy > 0 || p.last_seen.elapsed() < PRESENT_GRACE)
            .count()
    }

    /// Takes a waiting connection and asks the iPhone to connect it to its own server. Tries the
    /// waiting connections newest first, since an older one is likelier to have gone stale.
    pub fn open(&self) -> Option<TcpStream> {
        self.open_within(OPEN_WAIT)
    }

    /// Like `open`, waiting up to `wait` for a free connection while an iPhone is connected.
    pub fn open_within(&self, wait: Duration) -> Option<TcpStream> {
        let preferred = self.present_phone().map(|p| p.name);
        let deadline = Instant::now() + wait;
        loop {
            let next = {
                let mut inner = self.inner.lock().unwrap();
                let index = loop {
                    let pick = inner
                        .waiting
                        .iter()
                        .rposition(|w| preferred.as_ref().is_none_or(|name| inner.phones.get(&w.phone).is_some_and(|p| &p.name == name)))
                        .or_else(|| if inner.waiting.is_empty() { None } else { Some(inner.waiting.len() - 1) });
                    if let Some(index) = pick {
                        break index;
                    }
                    // Wait only while an iPhone is connected: it sends a fresh connection right after
                    // each one is used. With no iPhone there is nothing to wait for.
                    let phone_here = inner
                        .phones
                        .values()
                        .any(|p| p.idle > 0 || p.busy > 0 || p.last_seen.elapsed() < PRESENT_GRACE);
                    let now = Instant::now();
                    if !phone_here || now >= deadline {
                        return None;
                    }
                    inner = self.arrived.wait_timeout(inner, deadline - now).unwrap().0;
                };
                let w = inner.waiting.remove(index);
                if let Some(p) = inner.phones.get_mut(&w.phone) {
                    p.idle = p.idle.saturating_sub(1);
                    p.busy += 1;
                }
                w
            };
            let (reply_tx, reply_rx) = mpsc::sync_channel(1);
            // If that connection's thread has just ended, the send fails or the reply is dropped;
            // either way the thread itself records the end.
            if next.ask.send(reply_tx).is_err() {
                continue;
            }
            match reply_rx.recv_timeout(HANDSHAKE_TIMEOUT + Duration::from_secs(1)) {
                Ok(Some(stream)) => return Some(stream),
                _ => continue, // that connection was stale; its thread records the end
            }
        }
    }

    fn register(&self, phone: &PhoneInfo) -> Option<(u64, Receiver<Reply>)> {
        let mut inner = self.inner.lock().unwrap();
        let entry = inner.phones.entry(phone.id.clone()).or_insert_with(|| Phone {
            name: String::new(),
            version: String::new(),
            idle: 0,
            busy: 0,
            last_seen: Instant::now(),
        });
        if entry.idle >= MAX_IDLE_PER_PHONE {
            return None;
        }
        entry.name = phone.name.clone();
        entry.version = phone.version.clone();
        entry.idle += 1;
        entry.last_seen = Instant::now();
        inner.next_tunnel += 1;
        let tunnel = inner.next_tunnel;
        let (ask_tx, ask_rx) = mpsc::sync_channel(1);
        inner.waiting.push(Waiting { tunnel, phone: phone.id.clone(), ask: ask_tx });
        drop(inner);
        self.arrived.notify_all();
        Some((tunnel, ask_rx))
    }

    /// A waiting connection's thread is ending without passing any bytes. If `open` took it in
    /// the meantime, it was counted as busy by then.
    fn dropped(&self, tunnel: u64, phone: &str) {
        let mut inner = self.inner.lock().unwrap();
        let was_waiting = match inner.waiting.iter().position(|w| w.tunnel == tunnel) {
            Some(index) => {
                inner.waiting.remove(index);
                true
            }
            None => false,
        };
        if let Some(p) = inner.phones.get_mut(phone) {
            if was_waiting {
                p.idle = p.idle.saturating_sub(1);
            } else {
                p.busy = p.busy.saturating_sub(1);
            }
            p.last_seen = Instant::now();
        }
        Self::forget_gone(&mut inner);
    }

    /// A connection that was taken by `open` has ended (used, or failed the handshake).
    fn finished(&self, phone: &str) {
        let mut inner = self.inner.lock().unwrap();
        if let Some(p) = inner.phones.get_mut(phone) {
            p.busy = p.busy.saturating_sub(1);
            p.last_seen = Instant::now();
        }
        Self::forget_gone(&mut inner);
    }

    fn forget_gone(inner: &mut Inner) {
        inner
            .phones
            .retain(|_, p| p.idle > 0 || p.busy > 0 || p.last_seen.elapsed() < PRESENT_GRACE * 10);
    }
}

/// Reads the phone's details from the tunnel request's headers. The name is percent-encoded,
/// since an iPhone's name can hold any character.
pub fn phone_info(id: Option<&str>, name: Option<&str>, version: Option<&str>) -> Option<PhoneInfo> {
    let clean = |s: &str, max: usize| -> String {
        let decoded = crate::protocol::percent_decode(s.trim()).unwrap_or_else(|| s.trim().to_string());
        decoded.chars().filter(|c| !c.is_control()).take(max).collect()
    };
    let id = clean(id?, 64);
    if id.is_empty() {
        return None;
    }
    let name = name.map(|n| clean(n, 80)).filter(|n| !n.is_empty()).unwrap_or_else(|| "iPhone".to_string());
    let version = version.map(|v| clean(v, 24)).unwrap_or_default();
    Some(PhoneInfo { id, name, version })
}

/// Keeps an accepted tunnel connection waiting until it's needed, then passes bytes through.
/// Runs on the connection's own thread and returns when the tunnel is done.
pub(crate) fn park(mut conn: Conn, tunnels: &PhoneTunnels, phone: &PhoneInfo) {
    let Some((tunnel, asks)) = tunnels.register(phone) else {
        conn.finish();
        return;
    };
    let since = Instant::now();
    let reply = loop {
        match asks.recv_timeout(Duration::from_millis(400)) {
            Ok(reply) => break Some(reply),
            Err(RecvTimeoutError::Disconnected) => break None,
            Err(RecvTimeoutError::Timeout) => {
                if since.elapsed() >= IDLE_LIMIT || conn.with_socket(peer_left) {
                    break None;
                }
            }
        }
    };
    let Some(reply) = reply else {
        tunnels.dropped(tunnel, &phone.id);
        conn.finish();
        return;
    };
    let ready = handshake(&mut conn).and_then(|()| local_pair());
    match ready {
        Ok((ours, theirs)) => {
            if reply.send(Some(theirs)).is_ok() {
                pump(&mut conn, ours);
            }
        }
        Err(_) => {
            let _ = reply.send(None);
        }
    }
    tunnels.finished(&phone.id);
    conn.finish();
}

/// True when the iPhone has closed the waiting connection (or sent anything, which it shouldn't).
fn peer_left(sock: &TcpStream) -> bool {
    if sock.set_nonblocking(true).is_err() {
        return true;
    }
    let mut probe = [0u8; 1];
    let left = match sock.peek(&mut probe) {
        Ok(_) => true, // 0 = closed; data = a TLS alert or something unexpected
        Err(e) => e.kind() != io::ErrorKind::WouldBlock,
    };
    let _ = sock.set_nonblocking(false);
    left
}

fn handshake(conn: &mut Conn) -> io::Result<()> {
    conn.with_socket(|sock| -> io::Result<()> {
        sock.set_write_timeout(Some(HANDSHAKE_TIMEOUT))?;
        sock.set_read_timeout(Some(HANDSHAKE_TIMEOUT))
    })?;
    conn.write_all(b"G")?;
    conn.flush()?;
    let mut answer = [0u8; 1];
    conn.read_exact(&mut answer)?;
    if answer[0] != b'K' {
        return Err(io::Error::new(io::ErrorKind::ConnectionRefused, "the iPhone could not reach its server"));
    }
    Ok(())
}

/// Two connected local sockets. The dashboard gets one; this thread keeps the other.
fn local_pair() -> io::Result<(TcpStream, TcpStream)> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let theirs = TcpStream::connect(listener.local_addr()?)?;
    let expected = theirs.local_addr()?;
    listener.set_nonblocking(true)?;
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        match listener.accept() {
            Ok((ours, from)) if from == expected => {
                ours.set_nonblocking(false)?;
                let _ = ours.set_nodelay(true);
                let _ = theirs.set_nodelay(true);
                return Ok((ours, theirs));
            }
            Ok(_) => continue, // someone else; ignore
            Err(e) if e.kind() == io::ErrorKind::WouldBlock && Instant::now() < deadline => {
                thread::sleep(Duration::from_millis(1));
            }
            Err(e) => return Err(e),
        }
    }
}

/// Passes bytes both ways until either side is done. Both sockets are read without waiting, and
/// written with waiting, so a full buffer on one side slows the other instead of losing data.
fn pump(conn: &mut Conn, local: TcpStream) {
    conn.with_socket(|sock| {
        let _ = sock.set_read_timeout(None);
        let _ = sock.set_write_timeout(Some(Duration::from_secs(120)));
    });
    let _ = local.set_write_timeout(Some(Duration::from_secs(120)));
    let mut local_reader = match local.try_clone() {
        Ok(s) => s,
        Err(_) => return,
    };
    let mut local_writer = local;
    let mut buf = vec![0u8; 64 * 1024];
    let mut pc_done = false;
    let mut nap = 0u64;
    let mut last_move = Instant::now();
    loop {
        // Nothing left to wait for, or a connection nobody is using any more.
        let quiet = last_move.elapsed();
        if (pc_done && quiet > Duration::from_secs(120)) || quiet > Duration::from_secs(600) {
            break;
        }
        let mut moved = false;

        // iPhone -> PC
        conn.with_socket(|sock| sock.set_nonblocking(true)).ok();
        let from_phone = conn.read(&mut buf);
        conn.with_socket(|sock| sock.set_nonblocking(false)).ok();
        match from_phone {
            Ok(0) => break,
            Ok(n) => {
                if local_writer.write_all(&buf[..n]).is_err() {
                    break;
                }
                moved = true;
            }
            Err(e) if is_wait(&e) => {}
            Err(_) => break,
        }

        // PC -> iPhone
        if !pc_done {
            let _ = local_reader.set_nonblocking(true);
            let from_pc = local_reader.read(&mut buf);
            let _ = local_reader.set_nonblocking(false);
            match from_pc {
                // The PC finished sending; keep passing the iPhone's answer until it closes.
                Ok(0) => pc_done = true,
                Ok(n) => {
                    if conn.write_all(&buf[..n]).and_then(|()| conn.flush()).is_err() {
                        break;
                    }
                    moved = true;
                }
                Err(e) if is_wait(&e) => {}
                Err(_) => break,
            }
        }

        if moved {
            nap = 0;
            last_move = Instant::now();
        } else {
            nap = (nap + 1).min(4);
            thread::sleep(Duration::from_millis(nap));
        }
    }
    let _ = local_writer.shutdown(Shutdown::Both);
}

fn is_wait(e: &io::Error) -> bool {
    matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut | io::ErrorKind::Interrupted)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn phone(id: &str, name: &str) -> PhoneInfo {
        PhoneInfo { id: id.into(), name: name.into(), version: "1.0.50".into() }
    }

    /// An iPhone stand-in: answers `G` by connecting to `server` and passing bytes through.
    fn fake_phone_tunnel(tunnels: SharedPhoneTunnels, server: std::net::SocketAddr, info: PhoneInfo) -> thread::JoinHandle<()> {
        let (pc_end, phone_end) = {
            let l = TcpListener::bind("127.0.0.1:0").unwrap();
            let a = TcpStream::connect(l.local_addr().unwrap()).unwrap();
            let (b, _) = l.accept().unwrap();
            (b, a)
        };
        let parker = {
            let tunnels = tunnels.clone();
            thread::spawn(move || park(Conn::Plain(pc_end), &tunnels, &info))
        };
        thread::spawn(move || {
            let mut phone_end = phone_end;
            let mut g = [0u8; 1];
            if phone_end.read_exact(&mut g).is_err() || g[0] != b'G' {
                return;
            }
            let upstream = TcpStream::connect(server).unwrap();
            phone_end.write_all(b"K").unwrap();
            let mut up_r = upstream.try_clone().unwrap();
            let mut up_w = upstream;
            let mut ph_r = phone_end.try_clone().unwrap();
            let mut ph_w = phone_end;
            let t = thread::spawn(move || {
                let _ = io::copy(&mut ph_r, &mut up_w);
                let _ = up_w.shutdown(Shutdown::Write);
            });
            let _ = io::copy(&mut up_r, &mut ph_w);
            let _ = ph_w.shutdown(Shutdown::Both);
            let _ = t.join();
        });
        parker
    }

    #[test]
    fn a_waiting_connection_carries_a_request_both_ways() {
        // The iPhone's own server: echoes back what it reads, upper-cased, then closes.
        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = server.local_addr().unwrap();
        thread::spawn(move || {
            let (mut s, _) = server.accept().unwrap();
            let mut got = vec![0u8; 5];
            s.read_exact(&mut got).unwrap();
            let big: Vec<u8> = (0..3_000_000u32).map(|i| (i % 251) as u8).collect();
            s.write_all(&got.to_ascii_uppercase()).unwrap();
            s.write_all(&big).unwrap();
        });
        let tunnels = PhoneTunnels::new();
        let parker = fake_phone_tunnel(tunnels.clone(), addr, phone("p1", "Amine's iPhone"));
        let deadline = Instant::now() + Duration::from_secs(5);
        while tunnels.present_phone().is_none() && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(tunnels.present_phone().unwrap().name, "Amine's iPhone");
        assert_eq!(tunnels.present_count(), 1);

        let mut s = tunnels.open().expect("tunnel opens");
        s.write_all(b"hello").unwrap();
        let mut back = Vec::new();
        s.read_to_end(&mut back).unwrap();
        assert_eq!(&back[..5], b"HELLO");
        assert_eq!(back.len(), 5 + 3_000_000);
        assert!(back[5..].iter().enumerate().all(|(i, b)| *b == (i % 251) as u8));
        parker.join().unwrap();
        // Used tunnels aren't reused.
        assert!(tunnels.open_within(Duration::from_millis(200)).is_none());
    }

    #[test]
    fn a_stale_connection_is_skipped() {
        let tunnels = PhoneTunnels::new();
        // A "phone" that never answers G.
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let _silent = TcpStream::connect(l.local_addr().unwrap()).unwrap();
        let (pc_end, _) = l.accept().unwrap();
        let t2 = tunnels.clone();
        let info = phone("p2", "Old phone");
        let parker = thread::spawn(move || park(Conn::Plain(pc_end), &t2, &info));
        let deadline = Instant::now() + Duration::from_secs(5);
        while tunnels.present_count() == 0 && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        let started = Instant::now();
        assert!(tunnels.open_within(Duration::from_millis(500)).is_none());
        assert!(started.elapsed() < Duration::from_secs(8));
        parker.join().unwrap();
    }

    #[test]
    fn a_closed_waiting_connection_is_forgotten() {
        let tunnels = PhoneTunnels::new();
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let phone_end = TcpStream::connect(l.local_addr().unwrap()).unwrap();
        let (pc_end, _) = l.accept().unwrap();
        let t2 = tunnels.clone();
        let info = phone("p3", "Closing phone");
        let parker = thread::spawn(move || park(Conn::Plain(pc_end), &t2, &info));
        let deadline = Instant::now() + Duration::from_secs(5);
        while tunnels.present_count() == 0 && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        drop(phone_end);
        parker.join().unwrap();
        assert!(tunnels.inner.lock().unwrap().waiting.is_empty());
        assert!(tunnels.open_within(Duration::from_millis(200)).is_none());
    }

    #[test]
    fn open_waits_for_the_iphone_to_send_a_new_connection() {
        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = server.local_addr().unwrap();
        thread::spawn(move || {
            for s in server.incoming().take(2) {
                let mut s = s.unwrap();
                s.write_all(b"ok").unwrap();
            }
        });
        let tunnels = PhoneTunnels::new();
        let first = fake_phone_tunnel(tunnels.clone(), addr, phone("p4", "Busy phone"));
        let deadline = Instant::now() + Duration::from_secs(5);
        while tunnels.present_count() == 0 && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        let mut a = tunnels.open().expect("first opens");
        let mut got = Vec::new();
        a.read_to_end(&mut got).unwrap();
        first.join().unwrap();
        // No connection waits now; the iPhone sends the next one a moment later.
        let t2 = tunnels.clone();
        let later = thread::spawn(move || {
            thread::sleep(Duration::from_millis(400));
            fake_phone_tunnel(t2, addr, phone("p4", "Busy phone"))
        });
        let started = Instant::now();
        let mut b = tunnels.open().expect("waits for the next connection");
        assert!(started.elapsed() >= Duration::from_millis(300));
        let mut got2 = Vec::new();
        b.read_to_end(&mut got2).unwrap();
        assert_eq!(got2, b"ok");
        later.join().unwrap().join().unwrap();
    }

    #[test]
    fn open_does_not_wait_without_an_iphone() {
        let tunnels = PhoneTunnels::new();
        let started = Instant::now();
        assert!(tunnels.open().is_none());
        assert!(started.elapsed() < Duration::from_millis(100));
    }

    #[test]
    fn wifi_visitors_show_for_a_while_newest_first() {
        let tunnels = PhoneTunnels::new();
        let a: IpAddr = "192.168.1.20".parse().unwrap();
        let b: IpAddr = "192.168.1.21".parse().unwrap();
        tunnels.visited(a);
        thread::sleep(Duration::from_millis(5));
        tunnels.visited(b);
        assert_eq!(tunnels.recent_visitors(), vec![b, a]);
        tunnels.visitors.lock().unwrap().insert(a, Instant::now() - VISITOR_GRACE - Duration::from_secs(1));
        assert_eq!(tunnels.recent_visitors(), vec![b]);
    }

    #[test]
    fn phone_details_are_cleaned() {
        let info = phone_info(Some("abc"), Some("Amine%E2%80%99s%20iPhone"), Some("1.0.50")).unwrap();
        assert_eq!(info.name, "Amine\u{2019}s iPhone");
        assert!(phone_info(None, Some("x"), None).is_none());
        assert!(phone_info(Some(" "), None, None).is_none());
        assert_eq!(phone_info(Some("a"), None, None).unwrap().name, "iPhone");
    }
}
