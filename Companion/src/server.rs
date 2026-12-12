//! Multi-threaded HTTP/1.1 keep-alive RFC 4918 WebDAV + `/_nx/v1/*` Fast Companion server.

use std::fs::{self, File, OpenOptions};
use std::io::{self, BufReader, Read, Seek, SeekFrom, Write};
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::collections::HashMap;
use std::thread;
use std::time::{Duration, Instant, SystemTime};

use crate::crypto::{base64_decode, constant_time_eq, generate_hex_id, Sha256};
use crate::fs_ops::{
    copy_item, create_dir, list_directory, measure_directory, move_item, mtime_epoch,
    normalize_logical_path, remove_item, replace_atomically, resolve_jailed_path, search_files,
    sha256_file, stat_entry, FsError, UploadManager, DEFAULT_UPLOAD_CHUNK_SIZE,
};
use crate::protocol::{
    format_http_date, json_escape, parse_byte_range, parse_flat_json_object, percent_decode,
    percent_encode_path, read_request_head, read_small_body, stream_request_body, xml_escape,
    HttpRequestHead, JsonVal,
};
use crate::self_update::{
    install, is_newer, parse_version, schedule_restart, validate_upload, SelfUpdateTarget,
    UpdateError, MAX_UPDATE_BYTES,
};
use crate::phone_tunnel::{self, SharedPhoneTunnels};
use crate::thumbs::{self, ThumbError};
use crate::tls::{CompanionTls, Conn, TLS_HANDSHAKE};

pub const COMPANION_VERSION: &str = env!("CARGO_PKG_VERSION");

/// Rotate persistent HTTP/1.1 connections periodically so no single `usbmuxd` or TCP socket
/// accumulates gigabytes of state without refreshing onto a clean channel.
pub(crate) const MAX_KEEPALIVE_REQUESTS: u64 = 32;
pub(crate) const MAX_KEEPALIVE_BYTES: u64 = 128 * 1024 * 1024;

#[derive(Debug, Clone)]
pub enum AuthMode {
    Token(String),
    Basic { username: String, password: String },
    Anonymous,
}

/// Small, expiring registry of authenticated phone-initiated transfer snapshots.
#[derive(Default)]
pub struct PhoneTransfers {
    entries: HashMap<String, (Instant, bool, String)>,
}
pub type SharedPhoneTransfers = Arc<Mutex<PhoneTransfers>>;

impl PhoneTransfers {
    fn prune(&mut self) {
        self.entries.retain(|_, (time, active, _)| time.elapsed() < Duration::from_secs(if *active { 10 } else { 4 }));
    }
    pub fn json(&mut self) -> String {
        self.prune();
        let mut entries: Vec<_> = self.entries.values().collect();
        entries.sort_by_key(|(time, _, _)| *time);
        format!("[{}]", entries.iter().map(|(_, _, json)| json.as_str()).collect::<Vec<_>>().join(","))
    }
    fn update(&mut self, query: &HashMap<String, String>) -> bool {
        let Some(id) = query.get("id").filter(|s| !s.is_empty() && s.len() <= 128) else { return false; };
        let Some(name) = query.get("name") else { return false; };
        let Some(direction) = query.get("direction").filter(|s| matches!(s.as_str(), "PC to PC" | "iPhone to PC" | "PC to iPhone")) else { return false; };
        let Some(state) = query.get("state").filter(|s| matches!(s.as_str(), "preparing" | "copying" | "paused" | "done" | "cancelled" | "failed")) else { return false; };
        let number = |key: &str| query.get(key).and_then(|s| s.parse::<u64>().ok());
        let (Some(index), Some(count), Some(bytes)) = (number("index"), number("count"), number("bytes")) else { return false; };
        if index == 0 || count < index { return false; }
        let Some(speed) = query.get("speed").and_then(|s| s.parse::<f64>().ok()).filter(|n| n.is_finite() && *n >= 0.0) else { return false; };
        let total = number("total").map(|n| n.to_string()).unwrap_or_else(|| "null".into());
        let safe_name: String = name.chars().take(512).collect();
        let active = matches!(state.as_str(), "preparing" | "copying" | "paused");
        let json = format!("{{\"id\":{},\"name\":{},\"direction\":{},\"state\":{},\"index\":{index},\"count\":{count},\"bytes\":{bytes},\"total\":{total},\"speed\":{speed}}}", json_escape(id), json_escape(&safe_name), json_escape(direction), json_escape(state));
        self.prune();
        if self.entries.len() >= 16 && !self.entries.contains_key(id) {
            if let Some(old) = self.entries.iter().min_by_key(|(_, (time, _, _))| *time).map(|(k, _)| k.clone()) { self.entries.remove(&old); }
        }
        self.entries.insert(id.clone(), (Instant::now(), active, json));
        true
    }
}

#[derive(Clone)]
pub struct ServerConfig {
    pub phone_transfers: SharedPhoneTransfers,
    pub root: Arc<RwLock<PathBuf>>,
    pub hostname: String,
    pub auth: AuthMode,
    pub fast_extensions: bool,
    pub max_streams: usize,
    /// "Share over Wi-Fi". When off, only loopback connections (the reverse USB tunnel and this PC)
    /// are served; connections from the network are closed at once.
    pub lan_enabled: Arc<AtomicBool>,
    /// Windows Shell thumbnails at `/_nx/v1/thumb`.
    pub thumbnails: bool,
    /// Where `/_nx/v1/companion/update` installs a newer Companion (Windows, or a test file).
    pub self_update: Option<SelfUpdateTarget>,
    /// HTTPS for Wi-Fi. When set, a connection from the network must start TLS; loopback may use either.
    pub tls: Option<Arc<CompanionTls>>,
    /// Connections the iPhone leaves here so the dashboard can reach it over Wi-Fi.
    pub phone_tunnels: SharedPhoneTunnels,
}

impl ServerConfig {
    pub fn current_root(&self) -> PathBuf {
        self.root.read().unwrap().clone()
    }

    /// The Fast Companion features this server offers, as advertised in OPTIONS and `/caps`.
    pub fn feature_list(&self) -> Vec<&'static str> {
        let mut features = vec!["fast-list", "sha256", "range-download", "chunked-upload", "search", "measure"];
        if self.thumbnails {
            features.push("thumbnail");
        }
        if self.self_update.is_some() {
            features.push("self-update");
        }
        features
    }

    pub fn current_root_name(&self) -> String {
        let p = self.current_root();
        p.file_name()
            .and_then(|s| s.to_str())
            .filter(|s| !s.is_empty())
            .map(|s| s.to_string())
            .unwrap_or_else(|| {
                let raw = p.to_string_lossy();
                let cleaned = raw.trim_start_matches(r"\\?\").trim_end_matches(['\\', '/']);
                if cleaned.is_empty() {
                    "Shared".to_string()
                } else {
                    cleaned.to_string()
                }
            })
    }
}

pub struct CompanionServer {
    config: Arc<ServerConfig>,
    uploads: Arc<UploadManager>,
    listener: TcpListener,
    addr: SocketAddr,
    shutdown: Arc<AtomicBool>,
    slots: ConnectionSlots,
}

impl CompanionServer {
    pub fn bind(bind_addr: &str, config: ServerConfig) -> io::Result<Self> {
        let current = config.current_root();
        let canonical_root = fs::canonicalize(&current)?;
        if !canonical_root.is_dir() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Root path must be a directory",
            ));
        }
        *config.root.write().unwrap() = canonical_root;
        let listener = TcpListener::bind(bind_addr)?;
        let addr = listener.local_addr()?;
        Ok(Self {
            config: Arc::new(config),
            uploads: Arc::new(UploadManager::new()),
            listener,
            addr,
            shutdown: Arc::new(AtomicBool::new(false)),
            slots: ConnectionSlots::new(MAX_CONNECTIONS),
        })
    }

    /// Changes the connection limit; tests use a small one.
    #[cfg(test)]
    pub(crate) fn with_connection_limit(mut self, limit: usize) -> Self {
        self.slots = ConnectionSlots::new(limit);
        self
    }

    pub fn local_addr(&self) -> SocketAddr {
        self.addr
    }

    pub fn shutdown_handle(&self) -> Arc<AtomicBool> {
        self.shutdown.clone()
    }

    pub fn serve(self) -> io::Result<()> {
        self.listener.set_nonblocking(false)?;
        for stream_res in self.listener.incoming() {
            if self.shutdown.load(Ordering::Relaxed) {
                break;
            }
            match stream_res {
                Ok(stream) => {
                    if !self.config.lan_enabled.load(Ordering::Relaxed) {
                        let local = stream
                            .peer_addr()
                            .map(|a| a.ip().is_loopback())
                            .unwrap_or(false);
                        if !local {
                            let _ = stream.shutdown(Shutdown::Both);
                            continue;
                        }
                    }
                    // Each connection gets its own thread, so a flood of connections could tie up the PC.
                    // Past the limit, answer "busy, try again" and close.
                    let Some(slot) = self.slots.try_acquire() else {
                        refuse_busy(stream);
                        continue;
                    };
                    let config = self.config.clone();
                    let uploads = self.uploads.clone();
                    thread::spawn(move || {
                        let _slot = slot;
                        let _ = handle_connection(stream, config, uploads);
                    });
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(10));
                }
                Err(_) => {
                    if self.shutdown.load(Ordering::Relaxed) {
                        break;
                    }
                }
            }
        }
        Ok(())
    }
}

/// Most connections open at once. The app uses up to 4 transfer streams plus listings and thumbnails,
/// and Windows Explorer a few more, so this leaves plenty of room.
pub(crate) const MAX_CONNECTIONS: usize = 64;

/// Counts open connections. A slot is freed when its guard is dropped, however the thread ends.
#[derive(Clone)]
pub(crate) struct ConnectionSlots {
    open: Arc<AtomicUsize>,
    limit: usize,
}

pub(crate) struct ConnectionSlot {
    open: Arc<AtomicUsize>,
}

impl ConnectionSlots {
    pub(crate) fn new(limit: usize) -> Self {
        Self { open: Arc::new(AtomicUsize::new(0)), limit: limit.max(1) }
    }

    pub(crate) fn try_acquire(&self) -> Option<ConnectionSlot> {
        let mut current = self.open.load(Ordering::Acquire);
        loop {
            if current >= self.limit {
                return None;
            }
            match self.open.compare_exchange_weak(current, current + 1, Ordering::AcqRel, Ordering::Acquire) {
                Ok(_) => return Some(ConnectionSlot { open: self.open.clone() }),
                Err(actual) => current = actual,
            }
        }
    }

    #[cfg(test)]
    pub(crate) fn open_count(&self) -> usize {
        self.open.load(Ordering::Acquire)
    }
}

impl Drop for ConnectionSlot {
    fn drop(&mut self) {
        self.open.fetch_sub(1, Ordering::AcqRel);
    }
}

fn refuse_busy(mut stream: TcpStream) {
    let _ = stream.set_write_timeout(Some(Duration::from_secs(1)));
    let _ = stream.write_all(
        b"HTTP/1.1 503 Service Unavailable\r\nRetry-After: 1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    );
    let _ = stream.shutdown(Shutdown::Both);
}

/// A plain HTTP request from the network, when HTTPS is on: the app reads this answer and switches to https.
fn refuse_plain(mut stream: TcpStream) {
    let body = b"Use https:// to reach NewExplorer Companion over Wi-Fi.";
    let head = format!(
        "HTTP/1.1 426 Upgrade Required\r\nUpgrade: TLS/1.3, HTTP/1.1\r\nX-NewExplorer-Companion: 1\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));
    // Read the request first: closing with unread bytes makes Windows reset the connection, and
    // the reset can throw away this answer before the app reads it.
    let _ = stream.set_read_timeout(Some(Duration::from_millis(300)));
    let mut request = [0u8; 8192];
    let mut seen = 0usize;
    while seen < 64 * 1024 {
        match stream.read(&mut request) {
            Ok(0) => break,
            Ok(n) => {
                seen += n;
                if request[..n].windows(4).any(|w| w == b"\r\n\r\n") {
                    break;
                }
            }
            Err(_) => break,
        }
    }
    let _ = stream.write_all(head.as_bytes());
    let _ = stream.write_all(body);
    let _ = stream.flush();
    let _ = stream.shutdown(Shutdown::Write);
    // Give the app a moment to read the answer and close its side first.
    let _ = stream.set_read_timeout(Some(Duration::from_millis(500)));
    let _ = stream.read(&mut request);
}

fn handle_connection(
    stream: TcpStream,
    config: Arc<ServerConfig>,
    uploads: Arc<UploadManager>,
) -> io::Result<()> {
    let _ = stream.set_nodelay(true);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(90)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(90)));
    // Requests through the reverse USB tunnel arrive from loopback; Wi-Fi requests don't.
    let peer_ip = stream.peer_addr().map(|a| a.ip()).ok();
    let from_loopback = peer_ip.map(|ip| ip.is_loopback()).unwrap_or(false);

    let conn = match &config.tls {
        Some(tls) => {
            let mut first = [0u8; 1];
            let hello = matches!(stream.peek(&mut first), Ok(1)) && first[0] == TLS_HANDSHAKE;
            if hello {
                tls.accept(stream)?
            } else if from_loopback {
                Conn::Plain(stream)
            } else {
                // Over Wi-Fi the token and files would cross the network unencrypted.
                refuse_plain(stream);
                return Ok(());
            }
        }
        None => Conn::Plain(stream),
    };
    let mut writer = conn.try_clone()?;
    let mut reader = BufReader::with_capacity(64 * 1024, conn);
    let mut requests_served: u64 = 0;
    let mut bytes_transferred: u64 = 0;

    loop {
        let head = match read_request_head(&mut reader) {
            Ok(Some(h)) => h,
            Ok(None) => break,
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::TimedOut
                        | io::ErrorKind::WouldBlock
                        | io::ErrorKind::ConnectionReset
                        | io::ErrorKind::BrokenPipe
                        | io::ErrorKind::UnexpectedEof
                ) =>
            {
                break;
            }
            Err(_) => {
                let _ = write_simple_response(
                    &mut writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"Malformed HTTP request.",
                    false,
                    &[],
                );
                break;
            }
        };

        requests_served = requests_served.saturating_add(1);
        let req_body_len = head.content_length().unwrap_or(0);
        let keep_alive = head.wants_keep_alive()
            && requests_served < MAX_KEEPALIVE_REQUESTS
            && bytes_transferred.saturating_add(req_body_len) < MAX_KEEPALIVE_BYTES;

        if !is_authorized(&head, &config.auth) {
            // Drain small unauthenticated bodies or close connection cleanly.
            let www_auth = match &config.auth {
                AuthMode::Token(_) => "Basic realm=\"NewExplorer Companion\", charset=\"UTF-8\"",
                AuthMode::Basic { .. } => "Basic realm=\"NewExplorer Companion\", charset=\"UTF-8\"",
                AuthMode::Anonymous => "",
            };
            let extra = if www_auth.is_empty() {
                vec![]
            } else {
                vec![("WWW-Authenticate", www_auth)]
            };
            let _ = write_simple_response(
                &mut writer,
                401,
                "Unauthorized",
                "text/plain; charset=utf-8",
                b"Authentication required.",
                false,
                &extra,
            );
            break;
        }

        if let Some(ip) = peer_ip.filter(|_| !from_loopback) {
            config.phone_tunnels.visited(ip);
        }

        if head.method == "POST" && head.path == "/_nx/v1/phone-tunnel" {
            // The iPhone leaves this connection here for the dashboard ("Let my PC browse over
            // Wi-Fi"). Only over HTTPS, so its traffic can't be read on the network.
            let is_tls = matches!(reader.get_ref(), Conn::Tls(_));
            let _ = read_small_body(&mut reader, &head);
            let info = phone_tunnel::phone_info(
                head.header("x-nx-phone-id"),
                head.header("x-nx-phone-name"),
                head.header("x-nx-phone-version"),
            );
            let Some(info) = info.filter(|_| (is_tls || from_loopback) && reader.buffer().is_empty()) else {
                let _ = write_simple_response(
                    &mut writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"A phone link needs HTTPS and the phone's details.",
                    false,
                    &[],
                );
                break;
            };
            writer.write_all(b"HTTP/1.1 200 OK\r\nX-NewExplorer-Tunnel: 1\r\nContent-Length: 0\r\n\r\n")?;
            writer.flush()?;
            drop(writer);
            phone_tunnel::park(reader.into_inner(), &config.phone_tunnels, &info);
            return Ok(());
        }

        let (cont, payload_bytes) = dispatch_request(
            &head,
            &mut reader,
            &mut writer,
            &config,
            &uploads,
            keep_alive,
            from_loopback,
        )?;
        bytes_transferred = bytes_transferred.saturating_add(payload_bytes);
        if !cont || !keep_alive {
            break;
        }
    }
    writer.finish();
    Ok(())
}

fn is_authorized(head: &HttpRequestHead, mode: &AuthMode) -> bool {
    match mode {
        AuthMode::Anonymous => true,
        AuthMode::Token(expected) => {
            if let Some(auth) = head.header("authorization") {
                if let Some(bearer) = strip_prefix_ignore_ascii_case(auth.trim(), "bearer ") {
                    if token_matches(bearer, expected) {
                        return true;
                    }
                }
                if let Some(b64) = strip_prefix_ignore_ascii_case(auth.trim(), "basic ") {
                    if let Some(decoded) = base64_decode(b64.trim()) {
                        if let Ok(pair) = String::from_utf8(decoded) {
                            if let Some((_user, pass)) = pair.split_once(':') {
                                if token_matches(pass, expected) {
                                    return true;
                                }
                            }
                        }
                    }
                }
            }
            if let Some(hdr) = head.header("x-newexplorer-token") {
                if token_matches(hdr, expected) {
                    return true;
                }
            }
            false
        }
        AuthMode::Basic { username, password } => {
            let Some(auth) = head.header("authorization") else {
                return false;
            };
            let Some(b64) = strip_prefix_ignore_ascii_case(auth.trim(), "basic ") else {
                return false;
            };
            let Some(decoded) = base64_decode(b64.trim()) else {
                return false;
            };
            let Ok(pair) = String::from_utf8(decoded) else {
                return false;
            };
            let Some((u, p)) = pair.split_once(':') else {
                return false;
            };
            constant_time_eq(u.as_bytes(), username.as_bytes())
                && constant_time_eq(p.as_bytes(), password.as_bytes())
        }
    }
}

/// The pairing token is shown as `K7JK-8BAZ-577T`. Typed in lowercase, without the dashes or with
/// spaces, it still matches, because a phone keyboard makes the exact form tedious.
pub(crate) fn token_matches(given: &str, expected: &str) -> bool {
    fn plain(s: &str) -> Vec<u8> {
        s.bytes()
            .filter(|b| !matches!(b, b'-' | b' ' | b'\t'))
            .map(|b| b.to_ascii_uppercase())
            .collect()
    }
    let expected_plain = plain(expected);
    !expected_plain.is_empty() && constant_time_eq(&plain(given), &expected_plain)
}

fn strip_prefix_ignore_ascii_case<'a>(s: &'a str, prefix: &str) -> Option<&'a str> {
    if s.len() >= prefix.len() && s[..prefix.len()].eq_ignore_ascii_case(prefix) {
        Some(&s[prefix.len()..])
    } else {
        None
    }
}

/// Returns `Ok((can_keep_alive, payload_bytes))` for keep-alive rotation accounting.
fn dispatch_request(
    head: &HttpRequestHead,
    reader: &mut BufReader<Conn>,
    writer: &mut Conn,
    config: &ServerConfig,
    uploads: &UploadManager,
    keep_alive: bool,
    from_loopback: bool,
) -> io::Result<(bool, u64)> {
    // Fast Companion extensions under `/_nx/v1/`
    if head.path.starts_with("/_nx/v1/") {
        if !config.fast_extensions {
            write_simple_response(
                writer,
                404,
                "Not Found",
                "text/plain; charset=utf-8",
                b"Fast companion extensions are disabled.",
                false,
                &[],
            )?;
            return Ok((false, 0));
        }
        return handle_fast_api(head, reader, writer, config, uploads, keep_alive, from_loopback);
    }

    match head.method.as_str() {
        "OPTIONS" => {
            let _ = read_small_body(reader, head);
            let capabilities = config.feature_list().join(",");
            let mut extra: Vec<(&str, &str)> = vec![
                ("DAV", "1, 2"),
                (
                    "Allow",
                    "OPTIONS, GET, HEAD, PUT, DELETE, MKCOL, MOVE, COPY, PROPFIND",
                ),
                ("Accept-Ranges", "bytes"),
                ("MS-Author-Via", "DAV"),
            ];
            if config.fast_extensions {
                extra.push(("X-NewExplorer-Companion", "1"));
                extra.push(("X-NewExplorer-Version", COMPANION_VERSION));
                extra.push(("X-NewExplorer-Capabilities", capabilities.as_str()));
            }
            write_simple_response(writer, 200, "OK", "text/plain", b"", keep_alive, &extra)?;
            Ok((keep_alive, 0))
        }
        "PROPFIND" => {
            let _ = read_small_body(reader, head);
            handle_propfind(head, writer, config, keep_alive)?;
            Ok((keep_alive, 0))
        }
        "GET" | "HEAD" => {
            let _ = read_small_body(reader, head);
            handle_get_or_head(head, writer, config, keep_alive)
        }
        "PUT" => handle_webdav_put(head, reader, writer, config, keep_alive),
        "MKCOL" => {
            let _ = read_small_body(reader, head);
            match create_dir(&config.current_root(), &head.path) {
                Ok(()) => write_simple_response(
                    writer,
                    201,
                    "Created",
                    "text/plain",
                    b"",
                    keep_alive,
                    &[],
                )?,
                Err(e) => write_fs_error(writer, e, keep_alive)?,
            }
            Ok((keep_alive, 0))
        }
        "DELETE" => {
            let _ = read_small_body(reader, head);
            match remove_item(&config.current_root(), &head.path) {
                Ok(()) => write_simple_response(
                    writer,
                    204,
                    "No Content",
                    "text/plain",
                    b"",
                    keep_alive,
                    &[],
                )?,
                Err(e) => write_fs_error(writer, e, keep_alive)?,
            }
            Ok((keep_alive, 0))
        }
        "MOVE" | "COPY" => {
            let _ = read_small_body(reader, head);
            let Some(dest_hdr) = head.header("destination") else {
                write_simple_response(
                    writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"Missing Destination header.",
                    keep_alive,
                    &[],
                )?;
                return Ok((keep_alive, 0));
            };
            let dest_path = extract_destination_path(dest_hdr);
            let overwrite = head
                .header("overwrite")
                .map(|v| !v.trim().eq_ignore_ascii_case("F"))
                .unwrap_or(true);
            let res = if head.method == "MOVE" {
                move_item(&config.current_root(), &head.path, &dest_path, overwrite)
            } else {
                copy_item(&config.current_root(), &head.path, &dest_path, overwrite)
            };
            match res {
                Ok(existed) => {
                    let (code, reason) = if existed {
                        (204, "No Content")
                    } else {
                        (201, "Created")
                    };
                    write_simple_response(writer, code, reason, "text/plain", b"", keep_alive, &[])?;
                }
                Err(e) => write_fs_error(writer, e, keep_alive)?,
            }
            Ok((keep_alive, 0))
        }
        _ => {
            write_simple_response(
                writer,
                405,
                "Method Not Allowed",
                "text/plain; charset=utf-8",
                b"Method not allowed.",
                false,
                &[],
            )?;
            Ok((false, 0))
        }
    }
}

fn handle_fast_api(
    head: &HttpRequestHead,
    reader: &mut BufReader<Conn>,
    writer: &mut Conn,
    config: &ServerConfig,
    uploads: &UploadManager,
    keep_alive: bool,
    from_loopback: bool,
) -> io::Result<(bool, u64)> {
    let sub = &head.path["/_nx/v1/".len()..];

    if head.method == "POST" && sub == "transfer/status" {
        let _ = read_small_body(reader, head);
        let ok = config.phone_transfers.lock().unwrap().update(&head.query);
        write_simple_response(writer, if ok { 200 } else { 400 }, if ok { "OK" } else { "Bad Request" },
            "application/json", if ok { b"{}" } else { b"{\"error\":\"invalid transfer status\"}" }, keep_alive, &[])?;
        return Ok((keep_alive, 0));
    }

    if head.method == "GET" && sub == "caps" {
        let _ = read_small_body(reader, head);
        let features = config
            .feature_list()
            .iter()
            .map(|f| json_escape(f))
            .collect::<Vec<_>>()
            .join(",");
        let body = format!(
            "{{\"protocol\":1,\"version\":{},\"hostname\":{},\"root_name\":{},\"max_streams\":{},\"chunk_size\":{},\"features\":[{}]}}",
            json_escape(COMPANION_VERSION),
            json_escape(&config.hostname),
            json_escape(&config.current_root_name()),
            config.max_streams,
            DEFAULT_UPLOAD_CHUNK_SIZE,
            features
        );
        write_simple_response(
            writer,
            200,
            "OK",
            "application/json; charset=utf-8",
            body.as_bytes(),
            keep_alive,
            &[],
        )?;
        return Ok((keep_alive, 0));
    }

    if head.method == "GET" && sub == "list" {
        let _ = read_small_body(reader, head);
        let target = head.query.get("path").map(|s| s.as_str()).unwrap_or("/");
        match list_directory(&config.current_root(), target) {
            Ok(entries) => {
                use std::fmt::Write as _;
                let mut json = String::from("{\"entries\":[");
                for (i, e) in entries.iter().enumerate() {
                    if i > 0 {
                        json.push(',');
                    }
                    let mtime = mtime_epoch(e.modified)
                        .map(|t| format!("{t:.3}"))
                        .unwrap_or_else(|| "null".to_string());
                    let _ = write!(
                        json,
                        "{{\"name\":{},\"is_dir\":{},\"size\":{},\"mtime\":{}}}",
                        json_escape(&e.name),
                        if e.is_dir { "true" } else { "false" },
                        e.size,
                        mtime
                    );
                }
                json.push_str("]}");
                write_simple_response(
                    writer,
                    200,
                    "OK",
                    "application/json; charset=utf-8",
                    json.as_bytes(),
                    keep_alive,
                    &[],
                )?;
            }
            Err(e) => write_fs_error(writer, e, keep_alive)?,
        }
        return Ok((keep_alive, 0));
    }

    if head.method == "GET" && sub == "stat" {
        let _ = read_small_body(reader, head);
        let target = head.query.get("path").map(|s| s.as_str()).unwrap_or("/");
        let want_sha = head
            .query
            .get("sha256")
            .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
            .unwrap_or(false);
        match stat_entry(&config.current_root(), target) {
            Ok(entry) => {
                let sha_field = if want_sha && !entry.is_dir {
                    let (_, full_path) = resolve_jailed_path(&config.current_root(), target).unwrap();
                    match sha256_file(&full_path) {
                        Ok((hex, _)) => json_escape(&hex),
                        Err(_) => "null".to_string(),
                    }
                } else {
                    "null".to_string()
                };
                let mtime = mtime_epoch(entry.modified)
                    .map(|t| format!("{t:.3}"))
                    .unwrap_or_else(|| "null".to_string());
                let json = format!(
                    "{{\"name\":{},\"path\":{},\"is_dir\":{},\"size\":{},\"mtime\":{},\"sha256\":{}}}",
                    json_escape(&entry.name),
                    json_escape(&entry.rel_path),
                    if entry.is_dir { "true" } else { "false" },
                    entry.size,
                    mtime,
                    sha_field
                );
                write_simple_response(
                    writer,
                    200,
                    "OK",
                    "application/json; charset=utf-8",
                    json.as_bytes(),
                    keep_alive,
                    &[],
                )?;
            }
            Err(e) => write_fs_error(writer, e, keep_alive)?,
        }
        return Ok((keep_alive, 0));
    }

    if head.method == "GET" && sub == "measure" {
        let _ = read_small_body(reader, head);
        let target = head.query.get("path").map(|s| s.as_str()).unwrap_or("/");
        match measure_directory(&config.current_root(), target) {
            Ok(m) => {
                let json = format!(
                    "{{\"bytes\":{},\"files\":{},\"folders\":{}}}",
                    m.bytes, m.files, m.folders
                );
                write_simple_response(
                    writer,
                    200,
                    "OK",
                    "application/json; charset=utf-8",
                    json.as_bytes(),
                    keep_alive,
                    &[],
                )?;
            }
            Err(e) => write_fs_error(writer, e, keep_alive)?,
        }
        return Ok((keep_alive, 0));
    }

    if head.method == "GET" && sub == "search" {
        let _ = read_small_body(reader, head);
        let target = head.query.get("path").map(|s| s.as_str()).unwrap_or("/");
        let q = head.query.get("q").map(|s| s.as_str()).unwrap_or("");
        let hidden = head
            .query
            .get("hidden")
            .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
            .unwrap_or(false);
        let limit = head
            .query
            .get("limit")
            .and_then(|v| v.parse::<usize>().ok())
            .unwrap_or(500);
        match search_files(&config.current_root(), target, q, hidden, limit) {
            Ok(hits) => {
                use std::fmt::Write as _;
                let mut json = String::from("{\"results\":[");
                for (i, h) in hits.iter().enumerate() {
                    if i > 0 {
                        json.push(',');
                    }
                    let mtime = mtime_epoch(h.modified)
                        .map(|t| format!("{t:.3}"))
                        .unwrap_or_else(|| "null".to_string());
                    let _ = write!(
                        json,
                        "{{\"name\":{},\"parent\":{},\"is_dir\":{},\"size\":{},\"mtime\":{}}}",
                        json_escape(&h.name),
                        json_escape(&h.parent_rel),
                        if h.is_dir { "true" } else { "false" },
                        h.size,
                        mtime
                    );
                }
                json.push_str("]}");
                write_simple_response(
                    writer,
                    200,
                    "OK",
                    "application/json; charset=utf-8",
                    json.as_bytes(),
                    keep_alive,
                    &[],
                )?;
            }
            Err(e) => write_fs_error(writer, e, keep_alive)?,
        }
        return Ok((keep_alive, 0));
    }

    if head.method == "GET" && sub == "thumb" {
        let _ = read_small_body(reader, head);
        return handle_thumbnail(head, writer, config, keep_alive);
    }

    if head.method == "POST" && sub == "companion/update" {
        return handle_companion_update(head, reader, writer, config, from_loopback);
    }

    if head.method == "POST" && sub == "upload/init" {
        let body = read_small_body(reader, head)?;
        let text = String::from_utf8_lossy(&body);
        let Some(obj) = parse_flat_json_object(&text) else {
            write_simple_response(
                writer,
                400,
                "Bad Request",
                "text/plain; charset=utf-8",
                b"Invalid JSON body.",
                keep_alive,
                &[],
            )?;
            return Ok((keep_alive, 0));
        };
        let Some(JsonVal::Str(path)) = obj.get("path") else {
            write_simple_response(
                writer,
                400,
                "Bad Request",
                "text/plain; charset=utf-8",
                b"Missing path.",
                keep_alive,
                &[],
            )?;
            return Ok((keep_alive, 0));
        };
        let size = match obj.get("size") {
            Some(JsonVal::Int(n)) if *n >= 0 => *n as u64,
            _ => {
                write_simple_response(
                    writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"Missing or invalid size.",
                    keep_alive,
                    &[],
                )?;
                return Ok((keep_alive, 0));
            }
        };
        let overwrite = matches!(obj.get("overwrite"), Some(JsonVal::Bool(true)));
        match uploads.init_upload(&config.current_root(), path, size, overwrite) {
            Ok(id) => {
                let json = format!(
                    "{{\"id\":{},\"chunk_size\":{},\"max_streams\":{}}}",
                    json_escape(&id),
                    DEFAULT_UPLOAD_CHUNK_SIZE,
                    config.max_streams
                );
                write_simple_response(
                    writer,
                    201,
                    "Created",
                    "application/json; charset=utf-8",
                    json.as_bytes(),
                    keep_alive,
                    &[],
                )?;
            }
            Err(e) => write_fs_error(writer, e, keep_alive)?,
        }
        return Ok((keep_alive, 0));
    }

    if let Some(rest) = sub.strip_prefix("upload/") {
        if head.method == "POST" && rest.ends_with("/commit") {
            let id = &rest[..rest.len() - "/commit".len()];
            let body = read_small_body(reader, head)?;
            let text = String::from_utf8_lossy(&body);
            let want_sha = parse_flat_json_object(&text).and_then(|m| match m.get("sha256") {
                Some(JsonVal::Str(s)) => Some(s.clone()),
                _ => None,
            });
            match uploads.commit_upload(id, want_sha.as_deref()) {
                Ok((size, sha256)) => {
                    let json = format!(
                        "{{\"ok\":true,\"size\":{},\"sha256\":{}}}",
                        size,
                        json_escape(&sha256)
                    );
                    write_simple_response(
                        writer,
                        200,
                        "OK",
                        "application/json; charset=utf-8",
                        json.as_bytes(),
                        keep_alive,
                        &[],
                    )?;
                }
                Err(e) => write_fs_error(writer, e, keep_alive)?,
            }
            return Ok((keep_alive, 0));
        }

        if head.method == "PUT" && !rest.contains('/') {
            let id = rest;
            let Some(offset) = head.query.get("offset").and_then(|v| v.parse::<u64>().ok()) else {
                write_simple_response(
                    writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"Missing or invalid offset query parameter.",
                    false,
                    &[],
                )?;
                return Ok((false, 0));
            };
            let Some(chunk_len) = head.content_length() else {
                write_simple_response(
                    writer,
                    411,
                    "Length Required",
                    "text/plain; charset=utf-8",
                    b"Content-Length is required for chunk upload.",
                    false,
                    &[],
                )?;
                return Ok((false, 0));
            };
            if head.expects_continue() {
                writer.write_all(b"HTTP/1.1 100 Continue\r\n\r\n")?;
                writer.flush()?;
            }
            let write_res = uploads.write_chunk(id, offset, chunk_len, |write_slice| {
                stream_request_body(reader, head, Some(chunk_len), |bytes| write_slice(bytes))
            });
            match write_res {
                Ok(written) => {
                    let json = format!("{{\"written\":{written}}}");
                    write_simple_response(
                        writer,
                        200,
                        "OK",
                        "application/json; charset=utf-8",
                        json.as_bytes(),
                        keep_alive,
                        &[],
                    )?;
                    return Ok((keep_alive, written));
                }
                Err(e) => {
                    write_fs_error(writer, e, false)?;
                    return Ok((false, 0));
                }
            }
        }

        if head.method == "DELETE" && !rest.contains('/') {
            let _ = read_small_body(reader, head);
            let _ = uploads.abort_upload(rest);
            write_simple_response(
                writer,
                204,
                "No Content",
                "text/plain",
                b"",
                keep_alive,
                &[],
            )?;
            return Ok((keep_alive, 0));
        }
    }

    write_simple_response(
        writer,
        404,
        "Not Found",
        "text/plain; charset=utf-8",
        b"Unknown companion endpoint.",
        keep_alive,
        &[],
    )?;
    Ok((keep_alive, 0))
}

/// `GET /_nx/v1/thumb?path=…&px=…`: the thumbnail Windows shows for a file, as JPEG.
/// 404 means there is none (the app then keeps its type icon and doesn't ask again).
fn handle_thumbnail(
    head: &HttpRequestHead,
    writer: &mut Conn,
    config: &ServerConfig,
    keep_alive: bool,
) -> io::Result<(bool, u64)> {
    let not_found = |writer: &mut Conn, msg: &str| {
        write_simple_response(
            writer,
            404,
            "Not Found",
            "text/plain; charset=utf-8",
            msg.as_bytes(),
            keep_alive,
            &[],
        )
    };
    if !config.thumbnails {
        not_found(writer, "Thumbnails aren't available on this computer.")?;
        return Ok((keep_alive, 0));
    }
    let target = head.query.get("path").map(|s| s.as_str()).unwrap_or("/");
    let px = thumbs::clamp_px(head.query.get("px").and_then(|v| v.parse::<u32>().ok()));
    let full = match resolve_jailed_path(&config.current_root(), target) {
        Ok((_, full)) => full,
        Err(e) => {
            write_fs_error(writer, e, keep_alive)?;
            return Ok((keep_alive, 0));
        }
    };
    match fs::symlink_metadata(&full) {
        Ok(meta) if meta.is_file() => {}
        Ok(_) => {
            not_found(writer, "Only files have thumbnails.")?;
            return Ok((keep_alive, 0));
        }
        Err(e) => {
            write_fs_error(writer, FsError::from(e), keep_alive)?;
            return Ok((keep_alive, 0));
        }
    }
    match thumbs::thumbnail_jpeg(&full, px) {
        Ok(jpeg) => {
            write_simple_response(
                writer,
                200,
                "OK",
                "image/jpeg",
                &jpeg,
                keep_alive,
                &[("Cache-Control", "private, max-age=3600")],
            )?;
            Ok((keep_alive, jpeg.len() as u64))
        }
        Err(ThumbError::Failed(msg)) => {
            write_simple_response(
                writer,
                500,
                "Internal Server Error",
                "text/plain; charset=utf-8",
                msg.as_bytes(),
                keep_alive,
                &[],
            )?;
            Ok((keep_alive, 0))
        }
        Err(other) => {
            not_found(writer, &other.to_string())?;
            Ok((keep_alive, 0))
        }
    }
}

/// `POST /_nx/v1/companion/update`: replace this Companion with a newer build sent by NewExplorer
/// over the USB cable. Headers: `X-Companion-Version`, `X-Content-SHA256`, `Content-Length`.
/// Every refusal closes the connection, so an unread body is never taken as the next request.
fn handle_companion_update(
    head: &HttpRequestHead,
    reader: &mut BufReader<Conn>,
    writer: &mut Conn,
    config: &ServerConfig,
    from_loopback: bool,
) -> io::Result<(bool, u64)> {
    let refuse = |writer: &mut Conn, code: u16, reason: &str, msg: &str| {
        write_simple_response(
            writer,
            code,
            reason,
            "text/plain; charset=utf-8",
            msg.as_bytes(),
            false,
            &[],
        )
        .map(|_| (false, 0u64))
    };
    // A refusal before the body is read still takes it in (bounded), so the client sees the
    // answer instead of a reset connection.
    let refuse_unread = |reader: &mut BufReader<Conn>, writer: &mut Conn, code: u16, reason: &str, msg: &str| {
        if head.content_length().is_some_and(|n| n <= MAX_UPDATE_BYTES) {
            let _ = stream_request_body(reader, head, Some(MAX_UPDATE_BYTES), |_| Ok(()));
        }
        refuse(writer, code, reason, msg)
    };
    let Some(target) = config.self_update.clone() else {
        return refuse_unread(reader, writer, 404, "Not Found", "This Companion can't be updated from the phone.");
    };
    if !from_loopback {
        return refuse_unread(
            reader,
            writer,
            403,
            "Forbidden",
            "Connect the USB cable to update NewExplorer Companion.",
        );
    }
    let version = head.header("x-companion-version").unwrap_or("").trim().to_string();
    if parse_version(&version).is_none() {
        return refuse_unread(reader, writer, 400, "Bad Request", "Missing or invalid X-Companion-Version.");
    }
    if !is_newer(&version, COMPANION_VERSION) {
        let msg = format!("This Companion is already {COMPANION_VERSION}; it only installs newer versions.");
        return refuse_unread(reader, writer, 409, "Conflict", &msg);
    }
    let expected = head
        .header("x-content-sha256")
        .map(|v| v.trim().to_ascii_lowercase())
        .filter(|v| v.len() == 64 && v.bytes().all(|b| b.is_ascii_hexdigit()));
    let Some(expected) = expected else {
        return refuse_unread(reader, writer, 400, "Bad Request", "Missing or invalid X-Content-SHA256.");
    };
    let Some(length) = head.content_length() else {
        return refuse(writer, 411, "Length Required", "Content-Length is required.");
    };
    if length == 0 || length > MAX_UPDATE_BYTES {
        return refuse(writer, 413, "Payload Too Large", "The update has an impossible size.");
    }
    if head.expects_continue() {
        writer.write_all(b"HTTP/1.1 100 Continue\r\n\r\n")?;
        writer.flush()?;
    }
    let mut hasher = Sha256::new();
    let mut bytes = Vec::with_capacity(length as usize);
    let received = stream_request_body(reader, head, Some(MAX_UPDATE_BYTES), |chunk| {
        hasher.update(chunk);
        bytes.extend_from_slice(chunk);
        Ok(())
    });
    match received {
        Ok(n) if n == length => {}
        _ => return refuse(writer, 400, "Bad Request", "The update upload was interrupted."),
    }
    let actual = hasher.finalize_hex();
    if let Err(UpdateError::Rejected(code, msg)) = validate_upload(&bytes, &version, &expected, &actual) {
        return refuse(writer, code, "Rejected", &msg);
    }
    let staged = match target.staging_path() {
        Ok(p) => p,
        Err(e) => return refuse(writer, 500, "Internal Server Error", &format!("Couldn't stage the update: {e}")),
    };
    if let Err(e) = fs::write(&staged, &bytes) {
        let _ = fs::remove_file(&staged);
        return refuse(writer, 500, "Internal Server Error", &format!("Couldn't save the update: {e}"));
    }
    if let Err(e) = install(&target, &staged) {
        let _ = fs::remove_file(&staged);
        return refuse(
            writer,
            500,
            "Internal Server Error",
            &format!("Couldn't replace the Companion: {e}"),
        );
    }
    let body = format!(
        "{{\"ok\":true,\"version\":{},\"sha256\":{},\"restarting\":{}}}",
        json_escape(&version),
        json_escape(&actual),
        if target.relaunch { "true" } else { "false" }
    );
    write_simple_response(
        writer,
        202,
        "Accepted",
        "application/json; charset=utf-8",
        body.as_bytes(),
        false,
        &[],
    )?;
    schedule_restart(target);
    Ok((false, length))
}

fn handle_propfind(
    head: &HttpRequestHead,
    writer: &mut Conn,
    config: &ServerConfig,
    keep_alive: bool,
) -> io::Result<()> {
    let depth = head.header("depth").unwrap_or("1").trim();
    let target = match stat_entry(&config.current_root(), &head.path) {
        Ok(e) => e,
        Err(e) => return write_fs_error(writer, e, keep_alive),
    };

    let mut rows = vec![target.clone()];
    if depth != "0" && target.is_dir {
        match list_directory(&config.current_root(), &target.rel_path) {
            Ok(children) => rows.extend(children),
            Err(e) => return write_fs_error(writer, e, keep_alive),
        }
    }

    use std::fmt::Write as _;
    let mut xml = String::from(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<D:multistatus xmlns:D=\"DAV:\">\n",
    );
    let root_name = config.current_root_name();
    for row in rows {
        let mut href = percent_encode_path(&row.rel_path);
        if row.is_dir && !href.ends_with('/') {
            href.push('/');
        }
        let disp = if row.name.is_empty() {
            root_name.as_str()
        } else {
            row.name.as_str()
        };
        let modified = format_http_date(row.modified.unwrap_or(SystemTime::UNIX_EPOCH));
        let _ = write!(
            xml,
            "  <D:response>\n    <D:href>{}</D:href>\n    <D:propstat>\n      <D:prop>\n        <D:displayname>{}</D:displayname>\n        <D:getlastmodified>{}</D:getlastmodified>\n",
            xml_escape(&href),
            xml_escape(disp),
            xml_escape(&modified)
        );
        if row.is_dir {
            xml.push_str("        <D:resourcetype><D:collection/></D:resourcetype>\n");
        } else {
            let _ = write!(
                xml,
                "        <D:resourcetype/>\n        <D:getcontentlength>{}</D:getcontentlength>\n",
                row.size
            );
        }
        xml.push_str("      </D:prop>\n      <D:status>HTTP/1.1 200 OK</D:status>\n    </D:propstat>\n  </D:response>\n");
    }
    xml.push_str("</D:multistatus>\n");

    write_simple_response(
        writer,
        207,
        "Multi-Status",
        "application/xml; charset=utf-8",
        xml.as_bytes(),
        keep_alive,
        &[],
    )
}

fn handle_get_or_head(
    head: &HttpRequestHead,
    writer: &mut Conn,
    config: &ServerConfig,
    keep_alive: bool,
) -> io::Result<(bool, u64)> {
    let (_, path) = match resolve_jailed_path(&config.current_root(), &head.path) {
        Ok(pair) => pair,
        Err(e) => {
            write_fs_error(writer, e, keep_alive)?;
            return Ok((keep_alive, 0));
        }
    };
    let meta = match fs::symlink_metadata(&path) {
        Ok(m) => m,
        Err(e) => {
            write_fs_error(writer, FsError::from(e), keep_alive)?;
            return Ok((keep_alive, 0));
        }
    };
    if meta.file_type().is_symlink() {
        write_fs_error(
            writer,
            FsError::Forbidden("Symbolic links are unsupported.".to_string()),
            keep_alive,
        )?;
        return Ok((keep_alive, 0));
    }
    if meta.is_dir() {
        write_simple_response(
            writer,
            405,
            "Method Not Allowed",
            "text/plain; charset=utf-8",
            b"Use PROPFIND or /_nx/v1/list for directories.",
            keep_alive,
            &[],
        )?;
        return Ok((keep_alive, 0));
    }

    let file_size = meta.len();
    let modified = format_http_date(meta.modified().unwrap_or(SystemTime::UNIX_EPOCH));
    let range = match parse_byte_range(head.header("range"), file_size) {
        Ok(r) => r,
        Err(()) => {
            let content_range = format!("bytes */{file_size}");
            write_simple_response(
                writer,
                416,
                "Range Not Satisfiable",
                "text/plain; charset=utf-8",
                b"Requested range not satisfiable.",
                keep_alive,
                &[("Content-Range", content_range.as_str())],
            )?;
            return Ok((keep_alive, 0));
        }
    };

    let (status_line, start, length, content_range_hdr) = match range {
        Some((s, e)) => (
            "HTTP/1.1 206 Partial Content",
            s,
            e - s + 1,
            Some(format!("bytes {s}-{e}/{file_size}")),
        ),
        None => ("HTTP/1.1 200 OK", 0, file_size, None),
    };

    let mut file = match File::open(&path) {
        Ok(f) => f,
        Err(e) => {
            write_fs_error(writer, FsError::from(e), keep_alive)?;
            return Ok((keep_alive, 0));
        }
    };
    if start > 0 {
        file.seek(SeekFrom::Start(start))?;
    }

    let eff_keep_alive = keep_alive && (head.method == "HEAD" || length < MAX_KEEPALIVE_BYTES);
    let conn_hdr = if eff_keep_alive { "keep-alive" } else { "close" };
    let mut header_buf = format!(
        "{status_line}\r\nDate: {}\r\nLast-Modified: {modified}\r\nContent-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nContent-Length: {length}\r\nConnection: {conn_hdr}\r\n",
        format_http_date(SystemTime::now())
    );
    if let Some(cr) = content_range_hdr {
        header_buf.push_str(&format!("Content-Range: {cr}\r\n"));
    }
    header_buf.push_str("\r\n");
    writer.write_all(header_buf.as_bytes())?;

    if head.method == "HEAD" || length == 0 {
        writer.flush()?;
        return Ok((eff_keep_alive, 0));
    }

    let mut buf = vec![0u8; 256 * 1024];
    let mut remaining = length;
    while remaining > 0 {
        let to_read = (remaining as usize).min(buf.len());
        let n = file.read(&mut buf[..to_read])?;
        if n == 0 {
            return Ok((false, length.saturating_sub(remaining)));
        }
        writer.write_all(&buf[..n])?;
        remaining -= n as u64;
    }
    writer.flush()?;
    Ok((eff_keep_alive, length))
}

fn handle_webdav_put(
    head: &HttpRequestHead,
    reader: &mut BufReader<Conn>,
    writer: &mut Conn,
    config: &ServerConfig,
    keep_alive: bool,
) -> io::Result<(bool, u64)> {
    let (norm, target_path) = match resolve_jailed_path(&config.current_root(), &head.path) {
        Ok(pair) => pair,
        Err(e) => {
            write_fs_error(writer, e, false)?;
            return Ok((false, 0));
        }
    };
    if norm == "/" || target_path.is_dir() {
        write_simple_response(
            writer,
            409,
            "Conflict",
            "text/plain; charset=utf-8",
            b"Cannot PUT over a directory.",
            false,
            &[],
        )?;
        return Ok((false, 0));
    }
    let Some(parent) = target_path.parent() else {
        write_simple_response(
            writer,
            409,
            "Conflict",
            "text/plain; charset=utf-8",
            b"Missing parent directory.",
            false,
            &[],
        )?;
        return Ok((false, 0));
    };
    if !parent.exists() {
        write_simple_response(
            writer,
            409,
            "Conflict",
            "text/plain; charset=utf-8",
            b"Parent directory does not exist.",
            false,
            &[],
        )?;
        return Ok((false, 0));
    }

    let overwrite = head
        .header("overwrite")
        .map(|v| !v.trim().eq_ignore_ascii_case("F"))
        .unwrap_or(true);
    let existed = target_path.exists();
    if existed && !overwrite {
        write_simple_response(
            writer,
            412,
            "Precondition Failed",
            "text/plain; charset=utf-8",
            b"Target already exists.",
            false,
            &[],
        )?;
        return Ok((false, 0));
    }

    if head.expects_continue() {
        writer.write_all(b"HTTP/1.1 100 Continue\r\n\r\n")?;
        writer.flush()?;
    }

    let id = generate_hex_id()?;
    let staged = parent.join(format!(".NX-put-{id}"));
    let mut hasher = Sha256::new();
    let stream_res = (|| -> io::Result<u64> {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&staged)?;
        let written = stream_request_body(reader, head, None, |chunk| {
            hasher.update(chunk);
            file.write_all(chunk)
        })?;
        file.flush()?;
        Ok(written)
    })();

    let written = match stream_res {
        Ok(n) => n,
        Err(e) => {
            let _ = fs::remove_file(&staged);
            let _ = write_simple_response(
                writer,
                400,
                "Bad Request",
                "text/plain; charset=utf-8",
                format!("Upload interrupted: {e}").as_bytes(),
                false,
                &[],
            );
            return Ok((false, 0));
        }
    };

    if let Some(expected_sha) = head.header("x-content-sha256") {
        let actual_sha = hasher.finalize_hex();
        if !actual_sha.eq_ignore_ascii_case(expected_sha.trim()) {
            let _ = fs::remove_file(&staged);
            write_simple_response(
                writer,
                400,
                "Bad Request",
                "text/plain; charset=utf-8",
                b"SHA-256 verification failed.",
                keep_alive,
                &[],
            )?;
            return Ok((keep_alive, written));
        }
    }

    if let Err(e) = replace_atomically(&staged, &target_path) {
        let _ = fs::remove_file(&staged);
        write_fs_error(writer, e, keep_alive)?;
        return Ok((keep_alive, written));
    }

    let (code, reason) = if existed {
        (204, "No Content")
    } else {
        (201, "Created")
    };
    let len_str = written.to_string();
    write_simple_response(
        writer,
        code,
        reason,
        "text/plain",
        b"",
        keep_alive,
        &[("X-Bytes-Written", len_str.as_str())],
    )?;
    Ok((keep_alive, written))
}

fn extract_destination_path(dest: &str) -> String {
    let trimmed = dest.trim();
    let raw_path = if let Some(rest) = trimmed
        .strip_prefix("http://")
        .or_else(|| trimmed.strip_prefix("https://"))
    {
        match rest.find('/') {
            Some(idx) => &rest[idx..],
            None => "/",
        }
    } else {
        trimmed
    };
    let without_query = raw_path.split('?').next().unwrap_or(raw_path);
    let decoded = percent_decode(without_query).unwrap_or_else(|| without_query.to_string());
    normalize_logical_path(&decoded).unwrap_or(decoded)
}

fn write_fs_error(writer: &mut Conn, err: FsError, keep_alive: bool) -> io::Result<()> {
    let (code, reason) = match &err {
        FsError::Forbidden(_) => (403, "Forbidden"),
        FsError::NotFound(_) => (404, "Not Found"),
        FsError::Conflict(_) => (409, "Conflict"),
        FsError::BadRequest(_) => (400, "Bad Request"),
        FsError::Io(_) => (500, "Internal Server Error"),
    };
    let msg = err.to_string();
    write_simple_response(
        writer,
        code,
        reason,
        "text/plain; charset=utf-8",
        msg.as_bytes(),
        keep_alive,
        &[],
    )
}

fn write_simple_response(
    writer: &mut Conn,
    code: u16,
    reason: &str,
    content_type: &str,
    body: &[u8],
    keep_alive: bool,
    extra_headers: &[(&str, &str)],
) -> io::Result<()> {
    let conn = if keep_alive { "keep-alive" } else { "close" };
    let mut head = format!(
        "HTTP/1.1 {code} {reason}\r\nDate: {}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: {conn}\r\n",
        format_http_date(SystemTime::now()),
        body.len()
    );
    for (k, v) in extra_headers {
        head.push_str(&format!("{k}: {v}\r\n"));
    }
    head.push_str("\r\n");
    writer.write_all(head.as_bytes())?;
    if !body.is_empty() {
        writer.write_all(body)?;
    }
    writer.flush()
}

#[cfg(test)]
mod tests {

    #[test]
    fn the_token_can_be_typed_in_lowercase_without_dashes() {
        assert!(token_matches("K7JK-8BAZ-577T", "K7JK-8BAZ-577T"));
        assert!(token_matches("k7jk8baz577t", "K7JK-8BAZ-577T"));
        assert!(token_matches(" k7jk 8baz 577t ", "K7JK-8BAZ-577T"));
        assert!(!token_matches("k7jk8baz577", "K7JK-8BAZ-577T"));
        assert!(!token_matches("", "K7JK-8BAZ-577T"));
        assert!(!token_matches("", "---"));
    }

    use super::*;
    use crate::crypto::base64_encode;

    fn start_test_server(
        auth: AuthMode,
        fast_extensions: bool,
    ) -> (PathBuf, SocketAddr, Arc<AtomicBool>) {
        start_configured_server("127.0.0.1:0", auth, fast_extensions, true, None)
    }

    #[test]
    fn connection_slots_cap_and_free_on_drop() {
        let slots = ConnectionSlots::new(2);
        let a = slots.try_acquire().expect("first slot");
        let b = slots.try_acquire().expect("second slot");
        assert!(slots.try_acquire().is_none(), "third connection must be refused");
        assert_eq!(slots.open_count(), 2);
        drop(a);
        assert_eq!(slots.open_count(), 1);
        let c = slots.try_acquire().expect("a freed slot is reused");
        drop(b);
        drop(c);
        assert_eq!(slots.open_count(), 0);
    }

    #[test]
    fn server_answers_busy_past_the_connection_limit() {
        let dir = std::env::temp_dir().join(format!("nx-cap-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let cfg = ServerConfig {
            phone_transfers: Default::default(),
            root: Arc::new(RwLock::new(dir.clone())),
            hostname: "test-pc".to_string(),
            auth: AuthMode::Anonymous,
            fast_extensions: false,
            max_streams: 4,
            lan_enabled: Arc::new(AtomicBool::new(true)),
            thumbnails: false,
            self_update: None,
            tls: None,
            phone_tunnels: Default::default(),
        };
        let server = CompanionServer::bind("127.0.0.1:0", cfg).unwrap().with_connection_limit(1);
        let addr = server.local_addr();
        let flag = server.shutdown_handle();
        thread::spawn(move || {
            let _ = server.serve();
        });

        // The first connection holds the only slot while it sits idle.
        let first = TcpStream::connect(addr).unwrap();
        thread::sleep(Duration::from_millis(200));

        let mut second = TcpStream::connect(addr).unwrap();
        second.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut reply = String::new();
        let _ = second.read_to_string(&mut reply);
        assert!(reply.starts_with("HTTP/1.1 503"), "got {reply:?}");
        assert!(reply.contains("Retry-After: 1"));

        // Closing the first frees its slot for the next connection.
        drop(first);
        let mut answered = false;
        for _ in 0..50 {
            thread::sleep(Duration::from_millis(100));
            let Ok(mut probe) = TcpStream::connect(addr) else { continue };
            let _ = probe.set_read_timeout(Some(Duration::from_secs(5)));
            if probe.write_all(b"OPTIONS / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n").is_err() {
                continue;
            }
            let mut text = String::new();
            let _ = probe.read_to_string(&mut text);
            if text.starts_with("HTTP/1.1 200") {
                answered = true;
                break;
            }
        }
        assert!(answered, "a freed slot should serve the next request");

        flag.store(true, Ordering::Relaxed);
        let _ = TcpStream::connect(addr);
        let _ = fs::remove_dir_all(&dir);
    }

    fn start_configured_server(
        bind: &str,
        auth: AuthMode,
        fast_extensions: bool,
        lan_enabled: bool,
        self_update: Option<SelfUpdateTarget>,
    ) -> (PathBuf, SocketAddr, Arc<AtomicBool>) {
        start_server_with_tls(bind, auth, fast_extensions, lan_enabled, self_update, None)
    }

    fn start_server_with_tls(
        bind: &str,
        auth: AuthMode,
        fast_extensions: bool,
        lan_enabled: bool,
        self_update: Option<SelfUpdateTarget>,
        tls: Option<Arc<CompanionTls>>,
    ) -> (PathBuf, SocketAddr, Arc<AtomicBool>) {
        let dir = std::env::temp_dir().join(format!("nx-srv-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let cfg = ServerConfig {
            phone_transfers: Default::default(),
            root: Arc::new(RwLock::new(dir.clone())),
            hostname: "test-pc".to_string(),
            auth,
            fast_extensions,
            max_streams: 4,
            lan_enabled: Arc::new(AtomicBool::new(lan_enabled)),
            thumbnails: thumbs::supported(),
            self_update,
            tls,
            phone_tunnels: Default::default(),
        };
        let server = CompanionServer::bind(bind, cfg).unwrap();
        let addr = server.local_addr();
        let flag = server.shutdown_handle();
        thread::spawn(move || {
            let _ = server.serve();
        });
        (dir, addr, flag)
    }

    /// This machine's non-loopback IPv4 address, when it has one.
    fn network_ip() -> Option<std::net::IpAddr> {
        let sock = std::net::UdpSocket::bind("0.0.0.0:0").ok()?;
        sock.connect("192.0.2.1:80").ok()?;
        let ip = sock.local_addr().ok()?.ip();
        (!ip.is_loopback() && !ip.is_unspecified()).then_some(ip)
    }

    /// Accepts only the server certificate with this SHA-256, as the iPhone app does after you trust it.
    #[derive(Debug)]
    struct PinnedCert {
        fingerprint: String,
        provider: Arc<rustls::crypto::CryptoProvider>,
    }

    impl rustls::client::danger::ServerCertVerifier for PinnedCert {
        fn verify_server_cert(
            &self,
            end_entity: &rustls::pki_types::CertificateDer<'_>,
            _intermediates: &[rustls::pki_types::CertificateDer<'_>],
            _server_name: &rustls::pki_types::ServerName<'_>,
            _ocsp: &[u8],
            _now: rustls::pki_types::UnixTime,
        ) -> Result<rustls::client::danger::ServerCertVerified, rustls::Error> {
            if crate::tls::fingerprint(end_entity.as_ref()) == self.fingerprint {
                Ok(rustls::client::danger::ServerCertVerified::assertion())
            } else {
                Err(rustls::Error::General("certificate fingerprint changed".into()))
            }
        }

        fn verify_tls12_signature(
            &self,
            message: &[u8],
            cert: &rustls::pki_types::CertificateDer<'_>,
            dss: &rustls::DigitallySignedStruct,
        ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
            rustls::crypto::verify_tls12_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
        }

        fn verify_tls13_signature(
            &self,
            message: &[u8],
            cert: &rustls::pki_types::CertificateDer<'_>,
            dss: &rustls::DigitallySignedStruct,
        ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
            rustls::crypto::verify_tls13_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
        }

        fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
            self.provider.signature_verification_algorithms.supported_schemes()
        }
    }

    /// One request over TLS, trusting only the certificate with `fingerprint`. Err when the handshake fails.
    fn tls_request(addr: SocketAddr, fingerprint: &str, request: &[u8]) -> io::Result<String> {
        #[allow(deprecated)]
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let config = rustls::ClientConfig::builder_with_provider(provider.clone())
            .with_safe_default_protocol_versions()
            .unwrap()
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(PinnedCert { fingerprint: fingerprint.to_string(), provider }))
            .with_no_client_auth();
        let name = rustls::pki_types::ServerName::try_from("newexplorer-companion").unwrap();
        let conn = rustls::ClientConnection::new(Arc::new(config), name).unwrap();
        let sock = TcpStream::connect(addr)?;
        sock.set_read_timeout(Some(Duration::from_secs(10)))?;
        let mut tls = rustls::StreamOwned::new(conn, sock);
        tls.write_all(request)?;
        tls.flush()?;
        let mut resp = Vec::new();
        match tls.read_to_end(&mut resp) {
            Ok(_) => {}
            // Some peers close without a closing alert; what arrived still counts.
            Err(e) if e.kind() == io::ErrorKind::UnexpectedEof && !resp.is_empty() => {}
            Err(e) => return Err(e),
        }
        Ok(String::from_utf8_lossy(&resp).to_string())
    }

    #[test]
    fn the_iphone_can_leave_an_https_connection_for_the_dashboard() {
        let tls_dir = std::env::temp_dir().join(format!("nx-tls-{}", generate_hex_id().unwrap()));
        let tls = Arc::new(CompanionTls::load_or_create(&tls_dir).unwrap());
        let fingerprint = tls.fingerprint().to_string();
        let tunnels: SharedPhoneTunnels = Default::default();
        let dir = std::env::temp_dir().join(format!("nx-srv-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let server = CompanionServer::bind(
            "127.0.0.1:0",
            ServerConfig {
                phone_transfers: Default::default(),
                root: Arc::new(RwLock::new(dir.clone())),
                hostname: "test-pc".to_string(),
                auth: AuthMode::Token("TUN".to_string()),
                fast_extensions: true,
                max_streams: 4,
                lan_enabled: Arc::new(AtomicBool::new(true)),
                thumbnails: false,
                self_update: None,
                tls: Some(tls),
                phone_tunnels: tunnels.clone(),
            },
        )
        .unwrap();
        let addr = server.local_addr();
        let stop = server.shutdown_handle();
        thread::spawn(move || {
            let _ = server.serve();
        });

        // The iPhone's own server answers one request with a large body.
        let body: Vec<u8> = (0..2_500_000u32).map(|i| (i % 253) as u8).collect();
        let expected = body.clone();
        let phone_server = TcpListener::bind("127.0.0.1:0").unwrap();
        let phone_addr = phone_server.local_addr().unwrap();
        thread::spawn(move || {
            let (mut s, _) = phone_server.accept().unwrap();
            let mut reader = BufReader::new(s.try_clone().unwrap());
            let head = read_request_head(&mut reader).unwrap().unwrap();
            let upload = read_small_body(&mut reader, &head).unwrap();
            assert_eq!(upload, b"from the pc");
            write!(s, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len()).unwrap();
            s.write_all(&body).unwrap();
        });

        // The iPhone: HTTPS to the PC, pinned to its certificate, then waits for "G".
        let phone = thread::spawn(move || {
            #[allow(deprecated)]
            let provider = Arc::new(rustls::crypto::ring::default_provider());
            let config = rustls::ClientConfig::builder_with_provider(provider.clone())
                .with_safe_default_protocol_versions()
                .unwrap()
                .dangerous()
                .with_custom_certificate_verifier(Arc::new(PinnedCert { fingerprint, provider }))
                .with_no_client_auth();
            let name = rustls::pki_types::ServerName::try_from("newexplorer-companion").unwrap();
            let conn = rustls::ClientConnection::new(Arc::new(config), name).unwrap();
            let sock = TcpStream::connect(addr).unwrap();
            sock.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
            let mut tls = rustls::StreamOwned::new(conn, sock);
            tls.write_all(b"POST /_nx/v1/phone-tunnel HTTP/1.1\r\nHost: pc\r\nAuthorization: Bearer TUN\r\nX-NX-Phone-Id: abc\r\nX-NX-Phone-Name: Amine%27s%20iPhone\r\nX-NX-Phone-Version: 1.0.50\r\nContent-Length: 0\r\n\r\n").unwrap();
            tls.flush().unwrap();
            let mut head = Vec::new();
            let mut byte = [0u8; 1];
            while !head.ends_with(b"\r\n\r\n") {
                tls.read_exact(&mut byte).unwrap();
                head.push(byte[0]);
            }
            assert!(head.starts_with(b"HTTP/1.1 200"));
            tls.read_exact(&mut byte).unwrap();
            assert_eq!(byte[0], b'G');
            let mut upstream = TcpStream::connect(phone_addr).unwrap();
            tls.write_all(b"K").unwrap();
            tls.flush().unwrap();
            // Pass the PC's request on, then the answer back.
            let mut request = Vec::new();
            while !request.ends_with(b"from the pc") {
                tls.read_exact(&mut byte).unwrap();
                request.push(byte[0]);
            }
            upstream.write_all(&request).unwrap();
            let mut answer = Vec::new();
            upstream.read_to_end(&mut answer).unwrap();
            tls.write_all(&answer).unwrap();
            tls.flush().unwrap();
            tls.conn.send_close_notify();
            let _ = tls.flush();
        });

        let deadline = Instant::now() + Duration::from_secs(10);
        while tunnels.present_count() == 0 && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(tunnels.present_phone().unwrap().name, "Amine's iPhone");
        let mut s = tunnels.open().expect("the waiting connection opens");
        s.write_all(b"POST /x HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 11\r\nConnection: close\r\n\r\nfrom the pc").unwrap();
        s.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
        let mut resp = Vec::new();
        s.read_to_end(&mut resp).unwrap();
        let split = resp.windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4;
        assert!(resp.starts_with(b"HTTP/1.1 200"));
        assert_eq!(resp.len() - split, expected.len());
        assert!(resp[split..] == expected[..]);
        phone.join().unwrap();

        // Plain HTTP from loopback without the phone's details is refused.
        let (code, _, _) = raw_request(addr, "POST", "/_nx/v1/phone-tunnel", &[("Authorization", "Bearer TUN")], b"");
        assert_eq!(code, 400);
        stop.store(true, Ordering::SeqCst);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&tls_dir);
    }

    #[test]
    fn certificate_is_made_once_and_keeps_its_fingerprint() {
        let dir = std::env::temp_dir().join(format!("nx-tls-{}", generate_hex_id().unwrap()));
        let first = CompanionTls::load_or_create(&dir).unwrap();
        let again = CompanionTls::load_or_create(&dir).unwrap();
        assert_eq!(first.fingerprint(), again.fingerprint(), "the kept certificate is read back");
        assert_eq!(first.fingerprint().len(), 32 * 3 - 1, "32 hex pairs joined by colons");
        assert!(first.fingerprint().chars().all(|c| c == ':' || c.is_ascii_digit() || ('A'..='F').contains(&c)));
        let cert = fs::read(dir.join("companion-tls-cert.der")).unwrap();
        assert_eq!(crate::tls::fingerprint(&cert), first.fingerprint());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(dir.join("companion-tls-key.der")).unwrap().permissions().mode();
            assert_eq!(mode & 0o077, 0, "only this user can read the private key");
        }
        // A damaged file is replaced by a new certificate.
        fs::write(dir.join("companion-tls-key.der"), b"broken").unwrap();
        let fresh = CompanionTls::load_or_create(&dir).unwrap();
        assert_ne!(fresh.fingerprint(), first.fingerprint());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn wifi_needs_https_and_loopback_keeps_plain_http() {
        let tls_dir = std::env::temp_dir().join(format!("nx-tls-{}", generate_hex_id().unwrap()));
        let tls = Arc::new(CompanionTls::load_or_create(&tls_dir).unwrap());
        let fingerprint = tls.fingerprint().to_string();
        let (dir, addr, shutdown) =
            start_server_with_tls("0.0.0.0:0", AuthMode::Token("TLS".to_string()), true, true, None, Some(tls));
        let local = SocketAddr::from(([127, 0, 0, 1], addr.port()));
        let request = b"OPTIONS / HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer TLS\r\nConnection: close\r\n\r\n";
        // The USB tunnel arrives on loopback in plain HTTP.
        let (code, headers, _) = raw_request(local, "OPTIONS", "/", &[("Authorization", "Bearer TLS")], b"");
        assert_eq!(code, 200);
        assert!(headers.contains("X-NewExplorer-Companion: 1"));
        // HTTPS answers the same, with the kept certificate.
        let answer = tls_request(local, &fingerprint, request).unwrap();
        assert!(answer.starts_with("HTTP/1.1 200"), "{answer}");
        assert!(answer.contains("X-NewExplorer-Companion: 1"));
        // A different certificate is not accepted by a client that trusted this one.
        assert!(tls_request(local, "00:11", request).is_err());
        // From the network, plain HTTP is told to use https and gets nothing else.
        if let Some(ip) = network_ip() {
            let wifi = SocketAddr::new(ip, addr.port());
            let mut s = TcpStream::connect(wifi).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            s.write_all(request).unwrap();
            let mut resp = Vec::new();
            let _ = s.read_to_end(&mut resp);
            let resp = String::from_utf8_lossy(&resp);
            assert!(resp.starts_with("HTTP/1.1 426"), "{resp}");
            assert!(resp.contains("X-NewExplorer-Companion: 1"));
            assert!(!resp.contains("DAV:"), "no WebDAV answer over plain Wi-Fi");
            let answer = tls_request(wifi, &fingerprint, request).unwrap();
            assert!(answer.starts_with("HTTP/1.1 200"), "{answer}");
        }
        shutdown.store(true, Ordering::SeqCst);
        let _ = TcpStream::connect(local);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&tls_dir);
    }

    #[test]
    fn lan_switch_off_serves_loopback_and_closes_network_connections() {
        let (dir, addr, shutdown) = start_configured_server(
            "0.0.0.0:0",
            AuthMode::Token("LAN".to_string()),
            true,
            false,
            None,
        );
        let local = SocketAddr::from(([127, 0, 0, 1], addr.port()));
        let (code, _, _) = raw_request(local, "OPTIONS", "/", &[("Authorization", "Bearer LAN")], b"");
        assert_eq!(code, 200, "loopback (USB tunnel) keeps working with Wi-Fi sharing off");
        if let Some(ip) = network_ip() {
            let mut s = TcpStream::connect(SocketAddr::new(ip, addr.port())).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            let _ = s.write_all(b"OPTIONS / HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer LAN\r\n\r\n");
            let mut resp = Vec::new();
            let _ = s.read_to_end(&mut resp);
            assert!(resp.is_empty(), "a network peer must get no response when Wi-Fi sharing is off");
        }
        shutdown.store(true, Ordering::SeqCst);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn caps_and_options_advertise_thumbnail_and_self_update_only_when_available() {
        let token = ("Authorization", "Bearer CAPS");
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token("CAPS".to_string()), true);
        let (_, headers, _) = raw_request(addr, "OPTIONS", "/", &[token], b"");
        let (_, _, caps) = raw_request(addr, "GET", "/_nx/v1/caps", &[token], b"");
        let caps = String::from_utf8_lossy(&caps).to_string();
        assert_eq!(headers.contains("thumbnail"), cfg!(windows));
        assert_eq!(caps.contains("\"thumbnail\""), cfg!(windows));
        assert!(!headers.contains("self-update"));
        assert!(!caps.contains("self-update"));
        fs::write(dir.join("a.txt"), b"x").unwrap();
        let (code, _, _) = raw_request(addr, "GET", "/_nx/v1/thumb?path=/a.txt&px=64", &[token], b"");
        assert_ne!(code, 200, "plain text has no Shell thumbnail");
        if !cfg!(windows) {
            assert_eq!(code, 404, "non-Windows Companions have no thumbnails at all");
        }
        let (code, _, _) = raw_request(addr, "GET", "/_nx/v1/thumb?path=/../outside.txt", &[token], b"");
        assert!(code == 403 || code == 400 || code == 404, "path escapes stay jailed (got {code})");
        // Without a target, updates are refused outright.
        let exe = crate::self_update::tests::fake_companion_exe("99.0.0");
        let sha = {
            let mut h = Sha256::new();
            h.update(&exe);
            h.finalize_hex()
        };
        let (code, _, _) = raw_request(
            addr,
            "POST",
            "/_nx/v1/companion/update",
            &[token, ("X-Companion-Version", "99.0.0"), ("X-Content-SHA256", &sha)],
            &exe,
        );
        assert_eq!(code, 404);
        shutdown.store(true, Ordering::SeqCst);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn companion_update_checks_usb_version_digest_and_installs() {
        let work = std::env::temp_dir().join(format!("nx-upd-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&work).unwrap();
        let exe_path = work.join("newexplorer-companion.exe");
        fs::write(&exe_path, b"running build").unwrap();
        let target = SelfUpdateTarget { exe_path: exe_path.clone(), relaunch: false };
        let token = ("Authorization", "Bearer UPD");
        let (dir, addr, shutdown) = start_configured_server(
            "0.0.0.0:0",
            AuthMode::Token("UPD".to_string()),
            true,
            true,
            Some(target.clone()),
        );
        let local = SocketAddr::from(([127, 0, 0, 1], addr.port()));
        let (_, headers, caps) = raw_request(local, "GET", "/_nx/v1/caps", &[token], b"");
        assert!(String::from_utf8_lossy(&caps).contains("\"self-update\""), "{headers}");

        let sha_of = |bytes: &[u8]| {
            let mut h = Sha256::new();
            h.update(bytes);
            h.finalize_hex()
        };
        let newer = crate::self_update::tests::fake_companion_exe("99.0.0");
        let newer_sha = sha_of(&newer);
        let post = |version: &str, sha: &str, body: &[u8]| {
            raw_request(
                local,
                "POST",
                "/_nx/v1/companion/update",
                &[token, ("X-Companion-Version", version), ("X-Content-SHA256", sha)],
                body,
            )
        };

        // Not newer than this Companion.
        let same = crate::self_update::tests::fake_companion_exe(COMPANION_VERSION);
        let (code, _, _) = post(COMPANION_VERSION, &sha_of(&same), &same);
        assert_eq!(code, 409);
        let (code, _, _) = post("0.0.1", &sha_of(&same), &same);
        assert_eq!(code, 409);
        // Digest mismatch, wrong program, wrong marker, missing token.
        let (code, _, _) = post("99.0.0", &"0".repeat(64), &newer);
        assert_eq!(code, 400);
        let text = b"not a program".to_vec();
        let (code, _, _) = post("99.0.0", &sha_of(&text), &text);
        assert_eq!(code, 400);
        let (code, _, _) = post("98.0.0", &newer_sha, &newer);
        assert_eq!(code, 400);
        let (code, _, _) = raw_request(
            local,
            "POST",
            "/_nx/v1/companion/update",
            &[("X-Companion-Version", "99.0.0"), ("X-Content-SHA256", &newer_sha)],
            b"",
        );
        assert_eq!(code, 401);
        assert_eq!(fs::read(&exe_path).unwrap(), b"running build", "refused updates change nothing");

        // Over Wi-Fi the update is refused even with the right token.
        if let Some(ip) = network_ip() {
            let (code, _, _) = raw_request(
                SocketAddr::new(ip, addr.port()),
                "POST",
                "/_nx/v1/companion/update",
                &[token, ("X-Companion-Version", "99.0.0"), ("X-Content-SHA256", &newer_sha)],
                &newer,
            );
            assert_eq!(code, 403);
            assert_eq!(fs::read(&exe_path).unwrap(), b"running build");
        }

        let (code, _, body) = post("99.0.0", &newer_sha, &newer);
        assert_eq!(code, 202, "{}", String::from_utf8_lossy(&body));
        let body = String::from_utf8_lossy(&body).to_string();
        assert!(body.contains("\"version\":\"99.0.0\""));
        assert!(body.contains(&newer_sha));
        assert!(body.contains("\"restarting\":false"));
        assert_eq!(fs::read(&exe_path).unwrap(), newer);
        assert_eq!(fs::read(target.old_path()).unwrap(), b"running build");

        shutdown.store(true, Ordering::SeqCst);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&work);
    }

    fn raw_request(
        addr: SocketAddr,
        method: &str,
        target: &str,
        headers: &[(&str, &str)],
        body: &[u8],
    ) -> (u16, String, Vec<u8>) {
        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let mut req = format!("{method} {target} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n");
        for (k, v) in headers {
            req.push_str(&format!("{k}: {v}\r\n"));
        }
        if !body.is_empty() || matches!(method, "PUT" | "POST") {
            req.push_str(&format!("Content-Length: {}\r\n", body.len()));
        }
        req.push_str("\r\n");
        s.write_all(req.as_bytes()).unwrap();
        if !body.is_empty() {
            s.write_all(body).unwrap();
        }
        s.flush().unwrap();

        let mut resp = Vec::new();
        s.read_to_end(&mut resp).unwrap();
        let split = resp.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
        let header_text = String::from_utf8_lossy(&resp[..split]).to_string();
        let status = header_text
            .lines()
            .next()
            .unwrap()
            .split_whitespace()
            .nth(1)
            .unwrap()
            .parse::<u16>()
            .unwrap();
        (status, header_text, resp[split + 4..].to_vec())
    }

    #[test]
    fn auth_enforced_and_standard_webdav_crud_works() {
        let token = "SECRET-1234";
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token(token.to_string()), true);

        // Unauthenticated request rejected with 401.
        let (code, _, _) = raw_request(addr, "OPTIONS", "/", &[], b"");
        assert_eq!(code, 401);

        // Wrong token rejected with 401.
        let (code, _, _) = raw_request(
            addr,
            "OPTIONS",
            "/",
            &[("Authorization", "Bearer WRONG")],
            b"",
        );
        assert_eq!(code, 401);

        // Valid Bearer token works and advertises Companion headers.
        let auth = ("Authorization", "Bearer SECRET-1234");
        let (code, hdrs, _) = raw_request(addr, "OPTIONS", "/", &[auth], b"");
        assert_eq!(code, 200);
        assert!(hdrs.contains("DAV: 1, 2"));
        assert!(hdrs.contains("X-NewExplorer-Companion: 1"));

        // Basic auth with token as password also works (for generic WebDAV clients).
        let basic_val = format!("Basic {}", base64_encode(b"any:SECRET-1234"));
        let (code, _, _) = raw_request(addr, "OPTIONS", "/", &[("Authorization", &basic_val)], b"");
        assert_eq!(code, 200);

        // Traversal attempt blocked with 403.
        let (code, _, _) = raw_request(addr, "GET", "/../outside.txt", &[auth], b"");
        assert_eq!(code, 403);

        // MKCOL + PUT + PROPFIND + Range GET + MOVE (with case-only) + DELETE.
        let (code, _, _) = raw_request(addr, "MKCOL", "/Projects", &[auth], b"");
        assert_eq!(code, 201);

        let payload = b"0123456789abcdefghijklmnopqrstuvwxyz";
        let (code, _, _) = raw_request(addr, "PUT", "/Projects/note.txt", &[auth], payload);
        assert_eq!(code, 201);

        let (code, _, xml) = raw_request(
            addr,
            "PROPFIND",
            "/Projects",
            &[auth, ("Depth", "1")],
            b"",
        );
        assert_eq!(code, 207);
        let xml_str = String::from_utf8(xml).unwrap();
        assert!(xml_str.contains("/Projects/note.txt"));
        assert!(xml_str.contains("<D:getcontentlength>36</D:getcontentlength>"));

        // Byte-range download
        let (code, hdrs, part) = raw_request(
            addr,
            "GET",
            "/Projects/note.txt",
            &[auth, ("Range", "bytes=10-19")],
            b"",
        );
        assert_eq!(code, 206);
        assert!(hdrs.contains("Content-Range: bytes 10-19/36"));
        assert_eq!(part, b"abcdefghij");

        // MOVE
        let (code, _, _) = raw_request(
            addr,
            "MOVE",
            "/Projects/note.txt",
            &[
                auth,
                ("Destination", &format!("http://{addr}/Projects/NOTE.txt")),
                ("Overwrite", "F"),
            ],
            b"",
        );
        assert!(code == 201 || code == 204);
        let (code, _, body) = raw_request(addr, "GET", "/Projects/NOTE.txt", &[auth], b"");
        assert_eq!(code, 200);
        assert_eq!(body, payload);

        // DELETE folder recursively
        let (code, _, _) = raw_request(addr, "DELETE", "/Projects", &[auth], b"");
        assert_eq!(code, 204);
        assert!(!dir.join("Projects").exists());

        shutdown.store(true, Ordering::Relaxed);
        let _ = TcpStream::connect(addr);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn fast_companion_parallel_chunked_upload_abort_and_search_work() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token("FAST".to_string()), true);
        let auth = ("Authorization", "Bearer FAST");

        // Seed an existing file to verify abort preserves it untouched.
        let original = b"ORIGINAL-CONTENT-MUST-SURVIVE";
        fs::write(dir.join("keep.bin"), original).unwrap();

        // 1. Init chunked upload with overwrite=true, write chunk, then ABORT.
        let init_body = r#"{"path":"/keep.bin","size":1024,"overwrite":true}"#;
        let (code, _, resp) = raw_request(addr, "POST", "/_nx/v1/upload/init", &[auth], init_body.as_bytes());
        assert_eq!(code, 201);
        let parsed = parse_flat_json_object(&String::from_utf8(resp).unwrap()).unwrap();
        let id = match parsed.get("id") {
            Some(JsonVal::Str(s)) => s.clone(),
            _ => panic!("missing id"),
        };
        let (code, _, _) = raw_request(addr, "PUT", &format!("/_nx/v1/upload/{id}?offset=0"), &[auth], &[0xAA; 512]);
        assert_eq!(code, 200);
        let (code, _, _) = raw_request(addr, "DELETE", &format!("/_nx/v1/upload/{id}"), &[auth], b"");
        assert_eq!(code, 204);
        assert_eq!(fs::read(dir.join("keep.bin")).unwrap(), original);

        // 2. Parallel out-of-order 4-chunk upload with SHA-256 verification.
        let total = 512 * 1024usize;
        let data: Vec<u8> = (0..total).map(|i| ((i * 37 + 13) & 0xff) as u8).collect();
        let mut h = Sha256::new();
        h.update(&data);
        let expected_sha = h.finalize_hex();

        let init_body = format!(r#"{{"path":"/parallel.bin","size":{total},"overwrite":true}}"#);
        let (code, _, resp) = raw_request(addr, "POST", "/_nx/v1/upload/init", &[auth], init_body.as_bytes());
        assert_eq!(code, 201);
        let parsed = parse_flat_json_object(&String::from_utf8(resp).unwrap()).unwrap();
        let up_id = match parsed.get("id") {
            Some(JsonVal::Str(s)) => s.clone(),
            _ => panic!("missing id"),
        };

        // Upload 4 chunks concurrently out of order from 4 threads.
        let data_arc = Arc::new(data.clone());
        let mut handles = Vec::new();
        for chunk_idx in [3usize, 1, 2, 0] {
            let d = data_arc.clone();
            let uid = up_id.clone();
            handles.push(thread::spawn(move || {
                let offset = chunk_idx * 128 * 1024;
                let slice = &d[offset..offset + 128 * 1024];
                let (c, _, _) = raw_request(
                    addr,
                    "PUT",
                    &format!("/_nx/v1/upload/{uid}?offset={offset}"),
                    &[("Authorization", "Bearer FAST")],
                    slice,
                );
                assert_eq!(c, 200);
            }));
        }
        for handle in handles {
            handle.join().unwrap();
        }

        let commit_body = format!(r#"{{"sha256":"{expected_sha}"}}"#);
        let (code, _, resp) = raw_request(
            addr,
            "POST",
            &format!("/_nx/v1/upload/{up_id}/commit"),
            &[auth],
            commit_body.as_bytes(),
        );
        assert_eq!(code, 200);
        assert!(String::from_utf8_lossy(&resp).contains(&expected_sha));
        assert_eq!(fs::read(dir.join("parallel.bin")).unwrap(), data);

        // 3. Server-side stat + SHA-256, fast list, measure, and search.
        let (code, _, body) = raw_request(addr, "GET", "/_nx/v1/stat?path=/parallel.bin&sha256=1", &[auth], b"");
        assert_eq!(code, 200);
        assert!(String::from_utf8_lossy(&body).contains(&expected_sha));

        let (code, _, body) = raw_request(addr, "GET", "/_nx/v1/search?path=/&q=para", &[auth], b"");
        assert_eq!(code, 200);
        assert!(String::from_utf8_lossy(&body).contains("parallel.bin"));

        let (code, _, body) = raw_request(addr, "GET", "/_nx/v1/measure?path=/", &[auth], b"");
        assert_eq!(code, 200);
        assert!(String::from_utf8_lossy(&body).contains("\"files\":2"));

        shutdown.store(true, Ordering::Relaxed);
        let _ = TcpStream::connect(addr);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn disabled_fast_extensions_acts_as_pure_standard_webdav() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Anonymous, false);
        let (code, hdrs, _) = raw_request(addr, "OPTIONS", "/", &[], b"");
        assert_eq!(code, 200);
        assert!(hdrs.contains("DAV: 1, 2"));
        assert!(!hdrs.contains("X-NewExplorer-Companion"));

        let (code, _, _) = raw_request(addr, "GET", "/_nx/v1/caps", &[], b"");
        assert_eq!(code, 404);

        shutdown.store(true, Ordering::Relaxed);
        let _ = TcpStream::connect(addr);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn keep_alive_connection_rotates_after_request_budget() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Anonymous, true);

        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut reader = BufReader::new(s.try_clone().unwrap());

        for i in 1..=MAX_KEEPALIVE_REQUESTS {
            let req = format!(
                "GET /_nx/v1/caps HTTP/1.1\r\nHost: {addr}\r\nConnection: keep-alive\r\n\r\n"
            );
            s.write_all(req.as_bytes()).unwrap();
            s.flush().unwrap();

            let mut hdr = String::new();
            let mut content_len = 0usize;
            let mut saw_keep_alive = false;
            let mut saw_close = false;
            loop {
                let mut line = String::new();
                let n = std::io::BufRead::read_line(&mut reader, &mut line).unwrap();
                assert!(n > 0, "Unexpected EOF on request {i}");
                if line == "\r\n" || line == "\n" {
                    break;
                }
                let lower = line.to_ascii_lowercase();
                if let Some(v) = lower.strip_prefix("content-length:") {
                    content_len = v.trim().parse().unwrap();
                }
                if lower.starts_with("connection:") {
                    if lower.contains("keep-alive") {
                        saw_keep_alive = true;
                    }
                    if lower.contains("close") {
                        saw_close = true;
                    }
                }
                hdr.push_str(&line);
            }
            assert!(hdr.starts_with("HTTP/1.1 200 OK"), "Unexpected status on request {i}: {hdr}");
            let mut body = vec![0u8; content_len];
            reader.read_exact(&mut body).unwrap();

            if i < MAX_KEEPALIVE_REQUESTS {
                assert!(saw_keep_alive, "Expected keep-alive on request {i}");
                assert!(!saw_close, "Unexpected close on request {i}");
            } else {
                assert!(saw_close, "Expected Connection: close on request {i}");
            }
        }

        // Server must close cleanly right after the final rotated response.
        let mut extra = [0u8; 1];
        assert_eq!(reader.read(&mut extra).unwrap(), 0);

        shutdown.store(true, Ordering::Relaxed);
        let _ = TcpStream::connect(addr);
        let _ = fs::remove_dir_all(&dir);
    }
}
