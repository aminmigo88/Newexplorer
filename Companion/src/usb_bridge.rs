//! Bidirectional USB Bridge + Zero-CLI Localhost Control Dashboard (`127.0.0.1:8089`).
//!
//! Direction 1 (Laptop -> iPhone):
//!   - Watches Apple `usbmuxd` (or loopback test target) for NewExplorer USB Cable Mode (port 27889).
//!   - Serves embedded offline `web_ui.html` and proxies `/api/iphone/*` and `/iphone/dav/*`
//!     with zero full-file RAM buffering.
//!   - Supports direct USB-to-PC saving (`/_nx_ui/save-from-iphone`) and streaming Store-ZIP
//!     downloads (`/_nx_ui/download-zip`).
//!
//! Direction 2 (iPhone -> Laptop):
//!   - Maintains a hot pool of standby USB connections to iPhone reverse port 27890.
//!   - Sends `NX-REV 1 <hostname_b64> <token>\r\n`; when iPhone sends trigger byte `0x01`,
//!     connects to our local Fast Companion WebDAV server and splices TCP bytes bidirectionally.

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::config::{
    is_autostart_enabled, list_pc_roots, list_pc_subdirs, set_autostart_enabled,
    strip_verbatim_prefix, AppConfig,
};
use crate::crypto::{base64_encode, constant_time_eq, generate_hex_id, Crc32};
use crate::protocol::{
    json_escape, parse_flat_json_object, percent_encode_path, read_request_head, read_small_body,
    stream_request_body, HttpRequestHead, JsonVal,
};
use crate::phone_tunnel::SharedPhoneTunnels;
use crate::server::{SharedPhoneTransfers, COMPANION_VERSION};
use crate::usbmux::{
    connect_device_port, list_usb_devices, UsbError, UsbStream, UsbTransport,
    DEFAULT_IPHONE_USB_PORT, DEFAULT_REVERSE_USB_PORT,
};

const WEB_UI_HTML: &str = include_str!("web_ui.html");
const REVERSE_POOL_SIZE: usize = 6;
const SPLICE_BUF: usize = 128 * 1024;

#[derive(Debug, Clone)]
pub struct UsbStatusSnapshot {
    pub state: String, // "no_driver" | "waiting_for_iphone" | "waiting_for_app" | "connected"
    pub detail: String,
    pub device_id: Option<u32>,
    pub device_serial: Option<String>,
    pub iphone_version: Option<String>,
    /// How the dashboard reaches the iPhone when connected: "usb" or "wifi".
    pub link: &'static str,
}

impl Default for UsbStatusSnapshot {
    fn default() -> Self {
        Self {
            state: "waiting_for_iphone".to_string(),
            detail: String::new(),
            device_id: None,
            device_serial: None,
            iphone_version: None,
            link: "usb",
        }
    }
}

pub struct UsbBridgeConfig {
    pub phone_transfers: SharedPhoneTransfers,
    pub transport: UsbTransport,
    pub local_dav_addr: SocketAddr,
    pub reverse_token: String,
    pub hostname: String,
    pub shared_root: Arc<RwLock<PathBuf>>,
    pub config_path: Option<PathBuf>,
    pub app_config: Arc<RwLock<AppConfig>>,
    pub lan_url: String,
    pub lan_token: String,
    /// SHA-256 of the HTTPS certificate, shown so it can be checked against the iPhone; empty without HTTPS.
    pub lan_fingerprint: String,
    /// "Share over Wi-Fi", shared with the Fast Companion server (see `ServerConfig::lan_enabled`).
    pub lan_enabled: Arc<AtomicBool>,
    /// Connections the iPhone left at the Wi-Fi server ("Let my PC browse over Wi-Fi").
    pub phone_tunnels: SharedPhoneTunnels,
}

/// The dashboard's own session. Only pages served by this Companion get the secret cookie, so other
/// websites open in the browser can't use the dashboard's API (no CSRF), and requests for any other
/// host name are refused (no DNS rebinding). The iPhone PIN typed in the dashboard stays here, so it
/// never appears in links, browser history or the browser's storage.
struct UiSession {
    secret: String,
    port: u16,
    pin: RwLock<Option<String>>,
    save: Mutex<Option<Arc<Mutex<SaveProgress>>>>,
}

// Only explicit Save to PC jobs enter this meter; preview/range reads do not.
struct SaveProgress {
    id: String,
    started_ms: u128,
    name: String,
    index: usize,
    count: usize,
    bytes: u64,
    total: Option<u64>,
    item_start: Instant,
    state: &'static str,
    cancel: bool,
}

impl SaveProgress {
    fn active(&self) -> bool { matches!(self.state, "preparing" | "copying") }
    fn speed(&self) -> u64 {
        let seconds = self.item_start.elapsed().as_secs_f64();
        if seconds < 0.25 { 0 } else { (self.bytes as f64 / seconds) as u64 }
    }
    fn json(&self) -> String {
        format!("{{\"id\":{},\"name\":{},\"index\":{},\"count\":{},\"bytes\":{},\"total\":{},\"speed\":{},\"state\":{},\"cancel_requested\":{}}}",
            json_escape(&self.id), json_escape(&self.name), self.index, self.count,
            self.bytes, self.total.map(|n| n.to_string()).unwrap_or_else(|| "null".into()),
            self.speed(), json_escape(self.state), self.cancel)
    }
    fn report_target(&self) -> String {
        format!("/_nx_usb/transfer-status?id={}&started={}&name={}&index={}&count={}&bytes={}&total={}&speed={}&state={}",
            self.id, self.started_ms, encode_query_component(&self.name), self.index, self.count,
            self.bytes, self.total.map(|n| n.to_string()).unwrap_or_default(), self.speed(), self.state)
    }
}

// A guard makes every early error path terminal, including socket and disk failures.
struct SaveRun(Arc<Mutex<SaveProgress>>);
impl Drop for SaveRun {
    fn drop(&mut self) {
        let mut p = self.0.lock().unwrap();
        if p.active() { p.state = if p.cancel { "cancelled" } else { "failed" }; }
    }
}

// A separate connection reports the receiver's real byte count to the phone.
// Never block the data-transfer thread on UI telemetry; older phones may return 404.
fn report_save_progress(cfg: Arc<UsbBridgeConfig>, device: IphoneLink, pin: String, progress: Arc<Mutex<SaveProgress>>) {
    loop {
        let (target, active) = {
            let p = progress.lock().unwrap();
            (p.report_target(), p.active())
        };
        let result = (|| -> io::Result<u16> {
            let mut stream = connect_iphone(&cfg, device).map_err(io::Error::other)?;
            let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
            let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));
            write!(stream, "POST {target} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-NX-Pin: {pin}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")?;
            stream.flush()?;
            let mut line = String::new();
            BufReader::new(stream).read_line(&mut line)?;
            Ok(line.split_whitespace().nth(1).and_then(|v| v.parse().ok()).unwrap_or(502))
        })();
        if matches!(result, Ok(401 | 404)) || !active { return; }
        thread::sleep(Duration::from_millis(500));
    }
}

const UI_COOKIE: &str = "nx_ui";

pub struct UsbBridge {
    ui_addr: SocketAddr,
    shutdown: Arc<AtomicBool>,
    #[cfg(test)]
    status: Arc<RwLock<UsbStatusSnapshot>>,
    #[cfg(test)]
    reverse_ready: Arc<AtomicUsize>,
}

impl UsbBridge {
    pub fn start(ui_bind: &str, cfg: UsbBridgeConfig) -> io::Result<Self> {
        let listener = TcpListener::bind(ui_bind)?;
        let ui_addr = listener.local_addr()?;
        let ui = Arc::new(UiSession {
            secret: generate_hex_id()?,
            port: ui_addr.port(),
            pin: RwLock::new(None),
            save: Mutex::new(None),
        });
        let shutdown = Arc::new(AtomicBool::new(false));
        let status = Arc::new(RwLock::new(UsbStatusSnapshot::default()));
        let reverse_ready = Arc::new(AtomicUsize::new(0));
        let cfg = Arc::new(cfg);

        // 1. USB watcher thread.
        {
            let cfg_w = cfg.clone();
            let st_w = status.clone();
            let stop_w = shutdown.clone();
            thread::spawn(move || usb_watcher_loop(cfg_w, st_w, stop_w));
        }

        // 2. Pooled reverse-USB tunnel worker threads (Direction 2: iPhone -> Windows PC).
        for worker_idx in 0..REVERSE_POOL_SIZE {
            let cfg_r = cfg.clone();
            let st_r = status.clone();
            let ready_r = reverse_ready.clone();
            let stop_r = shutdown.clone();
            thread::spawn(move || reverse_worker_loop(worker_idx, cfg_r, st_r, ready_r, stop_r));
        }

        // 3. Localhost Dashboard + Streaming Proxy HTTP server.
        {
            let cfg_s = cfg.clone();
            let st_s = status.clone();
            let ready_s = reverse_ready.clone();
            let stop_s = shutdown.clone();
            let ui_s = ui.clone();
            thread::spawn(move || {
                let _ = listener.set_nonblocking(false);
                for incoming in listener.incoming() {
                    if stop_s.load(Ordering::Relaxed) {
                        break;
                    }
                    if let Ok(stream) = incoming {
                        let cfg_c = cfg_s.clone();
                        let st_c = st_s.clone();
                        let ready_c = ready_s.clone();
                        let ui_c = ui_s.clone();
                        thread::spawn(move || {
                            let _ = handle_ui_connection(stream, cfg_c, st_c, ready_c, ui_c);
                        });
                    }
                }
            });
        }

        Ok(Self {
            ui_addr,
            shutdown,
            #[cfg(test)]
            status,
            #[cfg(test)]
            reverse_ready,
        })
    }

    pub fn ui_addr(&self) -> SocketAddr {
        self.ui_addr
    }

    pub fn shutdown_handle(&self) -> Arc<AtomicBool> {
        self.shutdown.clone()
    }

    #[cfg(test)]
    pub fn status_snapshot(&self) -> UsbStatusSnapshot {
        self.status.read().unwrap().clone()
    }

    #[cfg(test)]
    pub fn reverse_ready_count(&self) -> usize {
        self.reverse_ready.load(Ordering::Relaxed)
    }
}

/// Checks if an existing Companion instance is already serving on `127.0.0.1:<ui_port>`.
pub fn is_existing_instance_running(ui_port: u16) -> bool {
    let Ok(addr) = format!("127.0.0.1:{ui_port}").parse::<SocketAddr>() else {
        return false;
    };
    let Ok(mut s) = TcpStream::connect_timeout(&addr, Duration::from_millis(350)) else {
        return false;
    };
    let _ = s.set_read_timeout(Some(Duration::from_millis(500)));
    let _ = s.set_write_timeout(Some(Duration::from_millis(500)));
    let req = format!(
        "GET /_nx_ui/health HTTP/1.1\r\nHost: 127.0.0.1:{ui_port}\r\nConnection: close\r\n\r\n"
    );
    if s.write_all(req.as_bytes()).is_err() {
        return false;
    }
    let mut buf = Vec::new();
    let _ = s.read_to_end(&mut buf);
    let text = String::from_utf8_lossy(&buf);
    text.contains("200 OK") && text.contains("\"ok\":true")
}

// MARK: - USB Device Watcher & Reverse Tunnel Pool

fn probe_iphone_ping(transport: &UsbTransport, device_id: u32) -> Option<String> {
    let mut s = connect_device_port(transport, device_id, DEFAULT_IPHONE_USB_PORT).ok()?;
    let _ = s.set_read_timeout(Some(Duration::from_secs(4)));
    let _ = s.set_write_timeout(Some(Duration::from_secs(4)));
    s.write_all(b"GET /_nx_usb/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
        .ok()?;
    s.flush().ok()?;
    let mut resp = Vec::new();
    let _ = s.read_to_end(&mut resp);
    let text = String::from_utf8_lossy(&resp);
    if !text.starts_with("HTTP/1.") || !text.contains("200") {
        return None;
    }
    let body = text.split_once("\r\n\r\n").map(|(_, b)| b).unwrap_or("");
    if let Some(obj) = parse_flat_json_object(body) {
        if let Some(JsonVal::Str(ver)) = obj.get("version") {
            return Some(ver.clone());
        }
    }
    Some("1.0".to_string())
}

fn usb_watcher_loop(
    cfg: Arc<UsbBridgeConfig>,
    status: Arc<RwLock<UsbStatusSnapshot>>,
    shutdown: Arc<AtomicBool>,
) {
    let poll_ms = match cfg.transport {
        UsbTransport::Loopback { .. } => 150,
        UsbTransport::Usbmuxd => 1200,
    };
    let mut consecutive_ping_misses: u8 = 0;
    while !shutdown.load(Ordering::Relaxed) {
        let prev = status.read().unwrap().clone();
        let next = match list_usb_devices(&cfg.transport) {
            Err(UsbError::NoDriver(msg)) => {
                consecutive_ping_misses = 0;
                UsbStatusSnapshot {
                    state: "no_driver".to_string(),
                    detail: msg,
                    device_id: None,
                    device_serial: None,
                    iphone_version: None,
                    link: "usb",
                }
            }
            Err(_) => {
                consecutive_ping_misses = 0;
                UsbStatusSnapshot {
                    state: "waiting_for_iphone".to_string(),
                    detail: String::new(),
                    device_id: None,
                    device_serial: None,
                    iphone_version: None,
                    link: "usb",
                }
            }
            Ok(devices) if devices.is_empty() => {
                consecutive_ping_misses = 0;
                UsbStatusSnapshot {
                    state: "waiting_for_iphone".to_string(),
                    detail: String::new(),
                    device_id: None,
                    device_serial: None,
                    iphone_version: None,
                    link: "usb",
                }
            }
            Ok(devices) => {
                // Prefer the first attached USB device that answers /_nx_usb/ping.
                let mut found: Option<UsbStatusSnapshot> = None;
                for dev in &devices {
                    if let Some(ver) = probe_iphone_ping(&cfg.transport, dev.device_id) {
                        found = Some(UsbStatusSnapshot {
                            state: "connected".to_string(),
                            detail: format!("NewExplorer {ver} over USB"),
                            device_id: Some(dev.device_id),
                            device_serial: Some(dev.serial.clone()),
                            iphone_version: Some(ver),
                            link: "usb",
                        });
                        break;
                    }
                }
                if let Some(conn) = found {
                    consecutive_ping_misses = 0;
                    conn
                } else if prev.state == "connected"
                    && prev
                        .device_id
                        .is_some_and(|id| devices.iter().any(|d| d.device_id == id))
                    && consecutive_ping_misses < 2
                {
                    // Avoid flickering out of "connected" if a heavy transfer briefly delays ping.
                    consecutive_ping_misses = consecutive_ping_misses.saturating_add(1);
                    prev
                } else {
                    consecutive_ping_misses = 0;
                    UsbStatusSnapshot {
                        state: "waiting_for_app".to_string(),
                        detail: "Open PC Connection in NewExplorer on your iPhone and tap Start USB Cable Mode.".to_string(),
                        device_id: Some(devices[0].device_id),
                        device_serial: Some(devices[0].serial.clone()),
                        iphone_version: None,
                        link: "usb",
                    }
                }
            }
        };
        // No iPhone answering over the cable: use one that left connections here over Wi-Fi.
        let next = if next.state != "connected" {
            match cfg.phone_tunnels.present_phone() {
                Some(phone) => UsbStatusSnapshot {
                    state: "connected".to_string(),
                    detail: format!("NewExplorer {} on {} over Wi-Fi", phone.version, phone.name),
                    device_id: None,
                    device_serial: None,
                    iphone_version: Some(phone.version),
                    link: "wifi",
                },
                None => next,
            }
        } else {
            next
        };
        *status.write().unwrap() = next;
        thread::sleep(Duration::from_millis(poll_ms));
    }
}

fn reverse_worker_loop(
    worker_idx: usize,
    cfg: Arc<UsbBridgeConfig>,
    status: Arc<RwLock<UsbStatusSnapshot>>,
    reverse_ready: Arc<AtomicUsize>,
    shutdown: Arc<AtomicBool>,
) {
    // Stagger initial connection attempts slightly to avoid burst contention.
    thread::sleep(Duration::from_millis((worker_idx as u64) * 35));
    let retry_ms = match cfg.transport {
        UsbTransport::Loopback { .. } => 120,
        UsbTransport::Usbmuxd => 900,
    };

    while !shutdown.load(Ordering::Relaxed) {
        let device_id = {
            let st = status.read().unwrap();
            if st.state == "connected" || st.state == "waiting_for_app" {
                st.device_id
            } else {
                None
            }
        };
        let Some(dev_id) = device_id else {
            thread::sleep(Duration::from_millis(retry_ms));
            continue;
        };

        let Ok(mut usb_stream) =
            connect_device_port(&cfg.transport, dev_id, DEFAULT_REVERSE_USB_PORT)
        else {
            thread::sleep(Duration::from_millis(retry_ms));
            continue;
        };

        let host_b64 = base64_encode(cfg.hostname.as_bytes());
        let greeting = format!("NX-REV 1 {host_b64} {}\r\n", cfg.reverse_token);
        if usb_stream.write_all(greeting.as_bytes()).is_err() || usb_stream.flush().is_err() {
            thread::sleep(Duration::from_millis(retry_ms));
            continue;
        }

        // Wait in standby pool until iPhone sends 0x01 ("GO") to claim this USB channel.
        reverse_ready.fetch_add(1, Ordering::SeqCst);
        let _ = usb_stream.set_read_timeout(Some(Duration::from_secs(2)));
        let mut trigger = [0u8; 1];
        let mut triggered = false;
        while !shutdown.load(Ordering::Relaxed) {
            match usb_stream.read(&mut trigger) {
                Ok(1) if trigger[0] == 0x01 => {
                    triggered = true;
                    break;
                }
                Ok(1) if trigger[0] == 0x00 => {
                    // Keepalive byte from iPhone.
                    continue;
                }
                Ok(0) => break, // iPhone closed standby socket.
                Ok(_) => break,
                Err(e)
                    if e.kind() == io::ErrorKind::WouldBlock
                        || e.kind() == io::ErrorKind::TimedOut =>
                {
                    continue;
                }
                Err(_) => break,
            }
        }
        reverse_ready.fetch_sub(1, Ordering::SeqCst);

        if !triggered || shutdown.load(Ordering::Relaxed) {
            thread::sleep(Duration::from_millis(retry_ms));
            continue;
        }

        // Hand off the active splice to a dedicated thread so this worker IMMEDIATELY replenishes
        // a fresh standby USB connection (preventing pool starvation under HTTP/1.1 keep-alive).
        struct SpliceGuard(&'static AtomicUsize);
        impl Drop for SpliceGuard {
            fn drop(&mut self) {
                self.0.fetch_sub(1, Ordering::SeqCst);
            }
        }
        static ACTIVE_SPLICES: AtomicUsize = AtomicUsize::new(0);
        let dav_addr = cfg.local_dav_addr;
        if ACTIVE_SPLICES.load(Ordering::Relaxed) < 64 {
            ACTIVE_SPLICES.fetch_add(1, Ordering::SeqCst);
            thread::spawn(move || {
                let _guard = SpliceGuard(&ACTIVE_SPLICES);
                let _ = usb_stream.set_read_timeout(Some(Duration::from_secs(300)));
                let _ = usb_stream.set_write_timeout(Some(Duration::from_secs(300)));
                if let Ok(local) = TcpStream::connect_timeout(&dav_addr, Duration::from_secs(5)) {
                    let _ = local.set_nodelay(true);
                    let _ = local.set_read_timeout(Some(Duration::from_secs(300)));
                    let _ = local.set_write_timeout(Some(Duration::from_secs(300)));
                    splice_usb_and_tcp(usb_stream, local);
                }
            });
        }
    }
}

fn splice_usb_and_tcp(mut usb_r: UsbStream, mut tcp_w: TcpStream) {
    let Ok(mut usb_w) = usb_r.try_clone() else {
        return;
    };
    let Ok(mut tcp_r) = tcp_w.try_clone() else {
        return;
    };
    let usb_stop = usb_r.try_clone().ok();
    let tcp_stop = tcp_w.try_clone().ok();

    let h = thread::spawn(move || {
        let mut buf = vec![0u8; SPLICE_BUF];
        let mut had_error = false;
        loop {
            match tcp_r.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    if usb_w.write_all(&buf[..n]).is_err() {
                        had_error = true;
                        break;
                    }
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => {
                    had_error = true;
                    break;
                }
            }
        }
        let _ = usb_w.flush();
        if let Some(u) = usb_stop {
            if had_error {
                u.shutdown_both();
            } else {
                // Clean half-close so rotated Connection: close HTTP responses finish without RST.
                u.shutdown_write();
            }
        }
    });

    let mut buf = vec![0u8; SPLICE_BUF];
    let mut had_error = false;
    loop {
        match usb_r.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                if tcp_w.write_all(&buf[..n]).is_err() {
                    had_error = true;
                    break;
                }
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => {
                had_error = true;
                break;
            }
        }
    }
    let _ = tcp_w.flush();
    if let Some(t) = tcp_stop {
        let mode = if had_error {
            std::net::Shutdown::Both
        } else {
            std::net::Shutdown::Write
        };
        let _ = t.shutdown(mode);
    }
    let _ = h.join();
}

// MARK: - Localhost Dashboard & Streaming HTTP/WebDAV Proxy Server

fn has_session_cookie(head: &HttpRequestHead, secret: &str) -> bool {
    head.header("cookie")
        .map(|cookies| {
            cookies.split(';').any(|part| {
                part.trim()
                    .strip_prefix(UI_COOKIE)
                    .and_then(|rest| rest.strip_prefix('='))
                    .map(|value| constant_time_eq(value.trim().as_bytes(), secret.as_bytes()))
                    .unwrap_or(false)
            })
        })
        .unwrap_or(false)
}

/// Who may use the dashboard. The page itself, the health probe and the WebDAV mount (which signs
/// in to the iPhone with the PIN) need no cookie; everything else needs this Companion's cookie.
fn ui_request_allowed(head: &HttpRequestHead, ui: &UiSession) -> Result<(), &'static str> {
    let own = |value: &str, scheme: &str| {
        let v = value.trim().to_ascii_lowercase();
        v == format!("{scheme}127.0.0.1:{}", ui.port) || v == format!("{scheme}localhost:{}", ui.port)
    };
    if !head.header("host").map(|h| own(h, "")).unwrap_or(false) {
        return Err("This dashboard only answers at http://127.0.0.1 on this PC.");
    }
    if let Some(origin) = head.header("origin") {
        if !own(origin, "http://") {
            return Err("Requests from other websites are not allowed.");
        }
    }
    let page = head.method == "GET" && (head.path == "/" || head.path == "/index.html");
    let cross_site = head
        .header("sec-fetch-site")
        .map(|v| v.trim().eq_ignore_ascii_case("cross-site"))
        .unwrap_or(false);
    if cross_site && !page {
        return Err("Requests from other websites are not allowed.");
    }
    let open = page
        || (head.method == "GET" && head.path == "/_nx_ui/health")
        || head.path.starts_with("/iphone/dav");
    if open || has_session_cookie(head, &ui.secret) {
        Ok(())
    } else {
        Err("Open NewExplorer Companion from its tray icon to use the dashboard.")
    }
}

fn handle_ui_connection(
    stream: TcpStream,
    cfg: Arc<UsbBridgeConfig>,
    status: Arc<RwLock<UsbStatusSnapshot>>,
    reverse_ready: Arc<AtomicUsize>,
    ui: Arc<UiSession>,
) -> io::Result<()> {
    let _ = stream.set_nodelay(true);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(120)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(120)));

    let mut writer = stream.try_clone()?;
    let mut reader = BufReader::with_capacity(64 * 1024, stream);

    let Some(head) = read_request_head(&mut reader)? else {
        return Ok(());
    };

    if let Err(message) = ui_request_allowed(&head, &ui) {
        if head.content_length().unwrap_or(0) <= crate::protocol::MAX_SMALL_BODY_BYTES as u64 {
            let _ = read_small_body(&mut reader, &head);
        }
        return write_resp(
            &mut writer,
            403,
            "Forbidden",
            "text/plain; charset=utf-8",
            message.as_bytes(),
            &[],
        );
    }

    // 1. Streaming proxy to iPhone USB HTTP/WebDAV Server (`127.0.0.1:27889`).
    if head.path.starts_with("/api/iphone/") || head.path == "/api/iphone" {
        let suffix = head.path.strip_prefix("/api/iphone").unwrap_or("/");
        let target_path = if suffix.is_empty() { "/" } else { suffix };
        let pin = ui.pin.read().unwrap().clone();
        return proxy_to_iphone(&head, target_path, &mut reader, &mut writer, &cfg, &status, false, pin.as_deref());
    }
    if head.path.starts_with("/iphone/dav") {
        // WebDAV apps sign in to the iPhone themselves (any user name, the PIN as password).
        let suffix = head.path.strip_prefix("/iphone").unwrap_or("/dav/");
        return proxy_to_iphone(&head, suffix, &mut reader, &mut writer, &cfg, &status, true, None);
    }

    // 2. Local Companion Dashboard & Control Endpoints.
    match (head.method.as_str(), head.path.as_str()) {
        ("GET", "/") | ("GET", "/index.html") => {
            let _ = read_small_body(&mut reader, &head);
            let cookie = format!("{UI_COOKIE}={}; Path=/; HttpOnly; SameSite=Strict", ui.secret);
            write_resp(
                &mut writer,
                200,
                "OK",
                "text/html; charset=utf-8",
                WEB_UI_HTML.as_bytes(),
                &[("Cache-Control", "no-store"), ("Set-Cookie", cookie.as_str())],
            )
        }
        ("GET", "/_nx_ui/health") => {
            let _ = read_small_body(&mut reader, &head);
            let body = format!(
                "{{\"ok\":true,\"version\":{}}}",
                json_escape(COMPANION_VERSION)
            );
            write_resp(
                &mut writer,
                200,
                "OK",
                "application/json; charset=utf-8",
                body.as_bytes(),
                &[],
            )
        }
        ("GET", "/_nx_ui/status") => {
            let _ = read_small_body(&mut reader, &head);
            let st = status.read().unwrap().clone();
            let root = strip_verbatim_prefix(&cfg.shared_root.read().unwrap());
            let rev = reverse_ready.load(Ordering::Relaxed);
            let body = format!(
                "{{\"version\":{},\"iphone_version\":{},\"hostname\":{},\"usb_state\":{},\"usb_detail\":{},\"device_serial\":{},\"reverse_ready\":{},\"shared_root\":{},\"autostart\":{},\"lan_url\":{},\"lan_token\":{},\"lan_fingerprint\":{},\"lan_enabled\":{},\"pin_set\":{},\"link\":{},\"wifi_phones\":{},\"wifi_visitors\":[{}]}}",
                json_escape(COMPANION_VERSION),
                st.iphone_version
                    .as_deref()
                    .map(json_escape)
                    .unwrap_or_else(|| "null".to_string()),
                json_escape(&cfg.hostname),
                json_escape(&st.state),
                json_escape(&st.detail),
                st.device_serial
                    .as_deref()
                    .map(json_escape)
                    .unwrap_or_else(|| "null".to_string()),
                rev,
                json_escape(&root),
                if is_autostart_enabled() { "true" } else { "false" },
                json_escape(&cfg.lan_url),
                json_escape(&cfg.lan_token),
                json_escape(&cfg.lan_fingerprint),
                if cfg.lan_enabled.load(Ordering::Relaxed) { "true" } else { "false" },
                if ui.pin.read().unwrap().is_some() { "true" } else { "false" },
                json_escape(st.link),
                cfg.phone_tunnels.present_count(),
                cfg.phone_tunnels
                    .recent_visitors()
                    .iter()
                    .map(|ip| json_escape(&ip.to_string()))
                    .collect::<Vec<_>>()
                    .join(",")
            );
            write_resp(
                &mut writer,
                200,
                "OK",
                "application/json; charset=utf-8",
                body.as_bytes(),
                &[("Cache-Control", "no-store")],
            )
        }
        ("GET", "/_nx_ui/browse-pc") => {
            let _ = read_small_body(&mut reader, &head);
            let req_path = head
                .query
                .get("path")
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| cfg.shared_root.read().unwrap().clone());
            let current = fs::canonicalize(&req_path).unwrap_or(req_path);
            let (parent, folders) = list_pc_subdirs(&current).unwrap_or((None, Vec::new()));
            let roots = list_pc_roots();

            use std::fmt::Write as _;
            let mut json = format!(
                "{{\"current\":{},\"parent\":{},\"roots\":[",
                json_escape(&strip_verbatim_prefix(&current)),
                parent.as_deref().map(json_escape).unwrap_or_else(|| "null".to_string())
            );
            for (i, r) in roots.iter().enumerate() {
                if i > 0 {
                    json.push(',');
                }
                let _ = write!(
                    json,
                    "{{\"name\":{},\"path\":{}}}",
                    json_escape(&r.name),
                    json_escape(&r.path)
                );
            }
            json.push_str("],\"folders\":[");
            for (i, f) in folders.iter().enumerate() {
                if i > 0 {
                    json.push(',');
                }
                let _ = write!(
                    json,
                    "{{\"name\":{},\"path\":{}}}",
                    json_escape(&f.name),
                    json_escape(&f.path)
                );
            }
            json.push_str("]}");
            write_resp(
                &mut writer,
                200,
                "OK",
                "application/json; charset=utf-8",
                json.as_bytes(),
                &[],
            )
        }
        ("POST", "/_nx_ui/config") => {
            let body = read_small_body(&mut reader, &head)?;
            let text = String::from_utf8_lossy(&body);
            let Some(obj) = parse_flat_json_object(&text) else {
                return write_resp(
                    &mut writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"Invalid JSON body.",
                    &[],
                );
            };
            if let Some(JsonVal::Str(new_root)) = obj.get("shared_root") {
                match fs::canonicalize(new_root) {
                    Ok(canon) if canon.is_dir() => {
                        *cfg.shared_root.write().unwrap() = canon.clone();
                        let mut app = cfg.app_config.write().unwrap();
                        app.shared_root = canon;
                        if let Some(ref p) = cfg.config_path {
                            let _ = app.save(p);
                        }
                    }
                    _ => {
                        return write_resp(
                            &mut writer,
                            400,
                            "Bad Request",
                            "text/plain; charset=utf-8",
                            b"Selected folder does not exist or is not accessible.",
                            &[],
                        );
                    }
                }
            }
            if let Some(JsonVal::Bool(share)) = obj.get("lan_enabled") {
                cfg.lan_enabled.store(*share, Ordering::SeqCst);
                let mut app = cfg.app_config.write().unwrap();
                app.lan_enabled = *share;
                if let Some(ref p) = cfg.config_path {
                    let _ = app.save(p);
                }
            }
            if let Some(JsonVal::Bool(enable)) = obj.get("autostart") {
                if let Err(e) = set_autostart_enabled(*enable) {
                    return write_resp(
                        &mut writer,
                        500,
                        "Internal Server Error",
                        "text/plain; charset=utf-8",
                        format!("Failed to update Windows startup: {e}").as_bytes(),
                        &[],
                    );
                }
            }
            write_resp(
                &mut writer,
                200,
                "OK",
                "application/json; charset=utf-8",
                b"{\"ok\":true}",
                &[],
            )
        }
        ("POST", "/_nx_ui/pin") => {
            let body = read_small_body(&mut reader, &head)?;
            let typed = parse_flat_json_object(&String::from_utf8_lossy(&body))
                .and_then(|m| match m.get("pin") {
                    Some(JsonVal::Str(s)) => Some(s.clone()),
                    _ => None,
                })
                .unwrap_or_default();
            let pin: String = typed.chars().filter(|c| !c.is_whitespace()).collect();
            if pin.is_empty() || pin.len() > 32 || !pin.chars().all(|c| c.is_ascii_alphanumeric()) {
                return write_resp(&mut writer, 400, "Bad Request", "text/plain; charset=utf-8", b"Enter the PIN shown on your iPhone.", &[]);
            }
            let Some(device_id) = current_connected_device(&status) else {
                return write_resp(&mut writer, 503, "Service Unavailable", "text/plain; charset=utf-8", b"NewExplorer on the iPhone is not connected.", &[]);
            };
            match open_iphone_get(&cfg, device_id, &pin, "/_nx_usb/roots") {
                Ok(_) => {
                    *ui.pin.write().unwrap() = Some(pin);
                    write_resp(&mut writer, 200, "OK", "application/json; charset=utf-8", b"{\"ok\":true}", &[])
                }
                Err(e) if e.contains("HTTP 401") => {
                    *ui.pin.write().unwrap() = None;
                    write_resp(&mut writer, 401, "Unauthorized", "application/json; charset=utf-8", b"{\"ok\":false,\"error\":\"Wrong PIN\"}", &[])
                }
                Err(e) => write_resp(&mut writer, 502, "Bad Gateway", "text/plain; charset=utf-8", e.as_bytes(), &[]),
            }
        }
        ("DELETE", "/_nx_ui/pin") => {
            let _ = read_small_body(&mut reader, &head);
            *ui.pin.write().unwrap() = None;
            write_resp(&mut writer, 200, "OK", "application/json; charset=utf-8", b"{\"ok\":true}", &[])
        }
        ("GET", "/_nx_ui/phone-transfers") => {
            let _ = read_small_body(&mut reader, &head);
            let body = cfg.phone_transfers.lock().unwrap().json();
            write_resp(&mut writer, 200, "OK", "application/json", body.as_bytes(), &[("Cache-Control", "no-store")])
        }
        ("GET", "/_nx_ui/transfer") => {
            let _ = read_small_body(&mut reader, &head);
            let body = ui.save.lock().unwrap().as_ref()
                .map(|p| p.lock().unwrap().json())
                .unwrap_or_else(|| "{\"state\":\"idle\"}".into());
            write_resp(&mut writer, 200, "OK", "application/json; charset=utf-8", body.as_bytes(), &[("Cache-Control", "no-store")])
        }
        ("POST", "/_nx_ui/transfer/cancel") => {
            let _ = read_small_body(&mut reader, &head);
            let mut accepted = false;
            if let Some(p) = ui.save.lock().unwrap().as_ref() {
                let mut p = p.lock().unwrap();
                if p.active() && head.query.get("id") == Some(&p.id) {
                    p.cancel = true;
                    accepted = true;
                }
            }
            if accepted {
                write_resp(&mut writer, 200, "OK", "application/json", b"{\"ok\":true}", &[])
            } else {
                write_resp(&mut writer, 409, "Conflict", "text/plain", b"That transfer is no longer active.", &[])
            }
        }
        ("POST", "/_nx_ui/save-from-iphone") => {
            let pin = session_pin(&ui, &head);
            handle_save_from_iphone(&head, &mut reader, &mut writer, &cfg, &status, &pin, &ui)
        }
        ("POST", "/_nx_ui/download-zip") => {
            let pin = session_pin(&ui, &head);
            handle_download_zip(&head, &mut reader, &mut writer, &cfg, &status, &pin)
        }
        _ => {
            let _ = read_small_body(&mut reader, &head);
            write_resp(
                &mut writer,
                404,
                "Not Found",
                "text/plain; charset=utf-8",
                b"Not Found",
                &[],
            )
        }
    }
}

/// The PIN the dashboard unlocked with, or one sent by a script on this PC.
fn session_pin(ui: &UiSession, head: &HttpRequestHead) -> String {
    ui.pin
        .read()
        .unwrap()
        .clone()
        .or_else(|| head.header("x-nx-pin").map(|p| p.trim().to_string()))
        .unwrap_or_default()
}

/// How to reach NewExplorer's server on the iPhone right now.
#[derive(Clone, Copy, Debug, PartialEq)]
enum IphoneLink {
    /// Through the USB cable, to this usbmux device.
    Usb(u32),
    /// Through a connection the iPhone left at the Wi-Fi server.
    Wifi,
}

fn current_connected_device(status: &Arc<RwLock<UsbStatusSnapshot>>) -> Option<IphoneLink> {
    let st = status.read().unwrap();
    if st.state != "connected" {
        return None;
    }
    match (st.link, st.device_id) {
        ("wifi", _) => Some(IphoneLink::Wifi),
        (_, Some(id)) => Some(IphoneLink::Usb(id)),
        _ => None,
    }
}

/// Opens a connection to NewExplorer's server on the iPhone, by cable or over Wi-Fi.
fn connect_iphone(cfg: &UsbBridgeConfig, link: IphoneLink) -> Result<UsbStream, String> {
    match link {
        IphoneLink::Usb(device_id) => connect_device_port(&cfg.transport, device_id, DEFAULT_IPHONE_USB_PORT)
            .map_err(|e| e.to_string()),
        IphoneLink::Wifi => cfg
            .phone_tunnels
            .open()
            .map(UsbStream::Tcp)
            .ok_or_else(|| "Could not reach NewExplorer on the iPhone over Wi-Fi.".to_string()),
    }
}

/// Transparent streaming HTTP/1.1 proxy from browser -> USB iPhone port 27889.
fn proxy_to_iphone(
    head: &HttpRequestHead,
    target_path: &str,
    client_reader: &mut BufReader<TcpStream>,
    client_writer: &mut TcpStream,
    cfg: &Arc<UsbBridgeConfig>,
    status: &Arc<RwLock<UsbStatusSnapshot>>,
    rewrite_dav_dest: bool,
    pin_override: Option<&str>,
) -> io::Result<()> {
    let Some(device_id) = current_connected_device(status) else {
        let _ = read_small_body(client_reader, head);
        return write_resp(
            client_writer,
            503,
            "Service Unavailable",
            "text/plain; charset=utf-8",
            b"NewExplorer on the iPhone is not connected.",
            &[],
        );
    };
    let Ok(mut upstream) = connect_iphone(cfg, device_id)
    else {
        let _ = read_small_body(client_reader, head);
        return write_resp(
            client_writer,
            502,
            "Bad Gateway",
            "text/plain; charset=utf-8",
            b"Could not reach NewExplorer on the iPhone.",
            &[],
        );
    };
    let _ = upstream.set_read_timeout(Some(Duration::from_secs(300)));
    let _ = upstream.set_write_timeout(Some(Duration::from_secs(300)));

    // Reconstruct raw query string cleanly from parsed query parameters.
    let mut full_target = percent_encode_path(target_path);
    if !head.query.is_empty() {
        full_target.push('?');
        let mut first = true;
        for (k, v) in &head.query {
            if !first {
                full_target.push('&');
            }
            first = false;
            full_target.push_str(&encode_query_component(k));
            full_target.push('=');
            full_target.push_str(&encode_query_component(v));
        }
    }

    let mut req_hdr = format!("{} {} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n", head.method, full_target);
    let forward_headers = [
        "x-nx-pin",
        "authorization",
        "range",
        "content-type",
        "depth",
        "overwrite",
        "destination",
        "accept",
    ];
    if let Some(pin) = pin_override {
        req_hdr.push_str(&format!("X-NX-Pin: {pin}\r\n"));
    }
    if rewrite_dav_dest {
        // WebDAV apps reach the iPhone at /iphone/dav/, so its links must start there too.
        req_hdr.push_str("X-NX-DAV-Base: /iphone\r\n");
    }
    for name in forward_headers {
        if pin_override.is_some() && (name == "x-nx-pin" || name == "authorization") {
            continue;
        }
        if let Some(val) = head.header(name) {
            let final_val = if rewrite_dav_dest && name == "destination" {
                val.replace("/iphone/dav", "/dav")
            } else {
                val.to_string()
            };
            req_hdr.push_str(&format!("{name}: {final_val}\r\n"));
        }
    }
    if let Some(cl) = head.content_length() {
        req_hdr.push_str(&format!("Content-Length: {cl}\r\n"));
    } else if head.is_chunked() {
        req_hdr.push_str("Transfer-Encoding: chunked\r\n");
    }
    req_hdr.push_str("\r\n");
    upstream.write_all(req_hdr.as_bytes())?;

    // Stream request body (supports multi-GB uploads from Windows -> iPhone with constant RAM!).
    if head.is_chunked() {
        // Re-encode decoded chunks so upstream always sees valid chunked framing.
        stream_request_body(client_reader, head, None, |chunk| {
            let prefix = format!("{:x}\r\n", chunk.len());
            upstream.write_all(prefix.as_bytes())?;
            upstream.write_all(chunk)?;
            upstream.write_all(b"\r\n")
        })?;
        upstream.write_all(b"0\r\n\r\n")?;
    } else if head.content_length().unwrap_or(0) > 0 {
        stream_request_body(client_reader, head, None, |chunk| upstream.write_all(chunk))?;
    }
    upstream.flush()?;

    // Stream raw HTTP response from iPhone straight back to browser/WebDAV client!
    let mut buf = vec![0u8; SPLICE_BUF];
    loop {
        match upstream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                if client_writer.write_all(&buf[..n]).is_err() {
                    break;
                }
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
    let _ = client_writer.flush();
    Ok(())
}

// MARK: - Direct USB-to-PC Save & Streaming Store-ZIP

#[derive(Debug, Clone)]
struct PullItem {
    kind: String, // "photo" | "file"
    id: String,
    root: String,
    path: String,
    name: String,
    format: String,
}

impl PullItem {
    fn iphone_download_target(&self) -> String {
        if self.kind == "photo" {
            let fmt = if self.format == "jpeg" { "jpeg" } else { "original" };
            format!(
                "/_nx_usb/photos/download?id={}&format={}",
                encode_query_component(&self.id),
                fmt
            )
        } else {
            format!(
                "/_nx_usb/files/download?root={}&path={}",
                encode_query_component(&self.root),
                encode_query_component(&self.path)
            )
        }
    }

    fn safe_filename(&self) -> String {
        let mut name = self
            .name
            .replace(['/', '\\', ':', '*', '?', '"', '<', '>', '|', '\0'], "_")
            .trim()
            .to_string();
        if name.is_empty() || name == "." || name == ".." {
            name = format!("item-{}.bin", generate_hex_id().unwrap_or_else(|_| "0".into()));
        }
        if self.kind == "photo" && self.format == "jpeg" {
            let lower = name.to_lowercase();
            if lower.ends_with(".heic") || lower.ends_with(".heif") {
                if let Some(stem) = name.rsplit_once('.').map(|(s, _)| s) {
                    name = format!("{stem}.jpg");
                }
            }
        }
        name
    }
}

/// Minimal zero-dependency parser for `{"items":[{...}, {...}]}`.
fn parse_pull_items(json_text: &str) -> Result<Vec<PullItem>, String> {
    let key_pos = json_text
        .find("\"items\"")
        .ok_or_else(|| "Missing 'items' field".to_string())?;
    let after = &json_text[key_pos + 7..];
    let arr_start = after
        .find('[')
        .ok_or_else(|| "Expected array for 'items'".to_string())?;
    let slice = &after[arr_start + 1..];

    let mut items = Vec::new();
    let bytes = slice.as_bytes();
    let mut i = 0usize;
    let mut in_str = false;
    let mut esc = false;
    let mut depth = 0usize;
    let mut obj_start: Option<usize> = None;

    while i < bytes.len() {
        let b = bytes[i];
        if in_str {
            if esc {
                esc = false;
            } else if b == b'\\' {
                esc = true;
            } else if b == b'"' {
                in_str = false;
            }
            i += 1;
            continue;
        }
        match b {
            b'"' => in_str = true,
            b'{' => {
                if depth == 0 {
                    obj_start = Some(i);
                }
                depth += 1;
            }
            b'}' => {
                if depth > 0 {
                    depth -= 1;
                    if depth == 0 {
                        if let Some(start) = obj_start.take() {
                            let obj_str = &slice[start..=i];
                            let map = parse_flat_json_object(obj_str)
                                .ok_or_else(|| "Invalid item object in JSON".to_string())?;
                            let get_str = |k: &str| -> String {
                                match map.get(k) {
                                    Some(JsonVal::Str(s)) => s.clone(),
                                    _ => String::new(),
                                }
                            };
                            items.push(PullItem {
                                kind: get_str("kind"),
                                id: get_str("id"),
                                root: get_str("root"),
                                path: get_str("path"),
                                name: get_str("name"),
                                format: get_str("format"),
                            });
                        }
                    }
                }
            }
            b']' if depth == 0 => break,
            _ => {}
        }
        i += 1;
    }
    Ok(items)
}

/// Opens a streaming GET request to iPhone port 27889, reads response status/headers, and returns
/// the body reader along with optional Content-Length.
fn open_iphone_get(
    cfg: &Arc<UsbBridgeConfig>,
    device_id: IphoneLink,
    pin: &str,
    target: &str,
) -> Result<(BufReader<UsbStream>, Option<u64>), String> {
    let mut s = connect_iphone(cfg, device_id)?;
    let _ = s.set_read_timeout(Some(Duration::from_secs(300)));
    let _ = s.set_write_timeout(Some(Duration::from_secs(60)));
    let req = format!(
        "GET {target} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-NX-Pin: {pin}\r\nConnection: close\r\n\r\n"
    );
    s.write_all(req.as_bytes()).map_err(|e| e.to_string())?;
    s.flush().map_err(|e| e.to_string())?;

    let mut reader = BufReader::with_capacity(64 * 1024, s);
    let mut status_line = String::new();
    reader.read_line(&mut status_line).map_err(|e| e.to_string())?;
    let code = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|c| c.parse::<u16>().ok())
        .unwrap_or(502);
    let mut headers: HashMap<String, String> = HashMap::new();
    loop {
        let mut line = String::new();
        let n = reader.read_line(&mut line).map_err(|e| e.to_string())?;
        if n == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
        }
    }
    if !(200..300).contains(&code) {
        return Err(format!("iPhone returned HTTP {code} for {target}"));
    }
    let content_length = headers
        .get("content-length")
        .and_then(|v| v.parse::<u64>().ok());
    Ok((reader, content_length))
}

fn unique_dest_path(dir: &Path, desired: &str) -> PathBuf {
    let candidate = dir.join(desired);
    if !candidate.exists() {
        return candidate;
    }
    let (stem, ext) = match desired.rsplit_once('.') {
        Some((s, e)) if !s.is_empty() => (s, format!(".{e}")),
        _ => (desired, String::new()),
    };
    for n in 1..10_000 {
        let alt = dir.join(format!("{stem} ({n}){ext}"));
        if !alt.exists() {
            return alt;
        }
    }
    dir.join(format!(
        "{stem}-{}{ext}",
        generate_hex_id().unwrap_or_else(|_| "dup".into())
    ))
}

fn handle_save_from_iphone(
    head: &HttpRequestHead,
    reader: &mut BufReader<TcpStream>,
    writer: &mut TcpStream,
    cfg: &Arc<UsbBridgeConfig>,
    status: &Arc<RwLock<UsbStatusSnapshot>>,
    pin: &str,
    ui: &UiSession,
) -> io::Result<()> {
    let body = read_small_body(reader, head)?;
    let Some(device_id) = current_connected_device(status) else {
        return write_resp(
            writer,
            503,
            "Service Unavailable",
            "text/plain; charset=utf-8",
            b"NewExplorer on the iPhone is not connected.",
            &[],
        );
    };
    let items = match parse_pull_items(&String::from_utf8_lossy(&body)) {
        Ok(list) if !list.is_empty() => list,
        Ok(_) => {
            return write_resp(
                writer,
                400,
                "Bad Request",
                "text/plain; charset=utf-8",
                b"No items selected.",
                &[],
            );
        }
        Err(e) => {
            return write_resp(
                writer,
                400,
                "Bad Request",
                "text/plain; charset=utf-8",
                e.as_bytes(),
                &[],
            );
        }
    };

    let progress = Arc::new(Mutex::new(SaveProgress {
        id: generate_hex_id()?,
        started_ms: SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis(),
        name: items[0].safe_filename(), index: 1, count: items.len(), bytes: 0,
        total: None, item_start: Instant::now(), state: "preparing", cancel: false,
    }));
    {
        let mut slot = ui.save.lock().unwrap();
        if slot.as_ref().is_some_and(|p| p.lock().unwrap().active()) {
            return write_resp(writer, 409, "Conflict", "text/plain", b"Another Save to PC job is active.", &[]);
        }
        *slot = Some(progress.clone());
    }
    let _run = SaveRun(progress.clone());
    let telemetry_cfg = cfg.clone();
    let telemetry_pin = pin.to_owned();
    let telemetry_progress = progress.clone();
    thread::spawn(move || report_save_progress(telemetry_cfg, device_id, telemetry_pin, telemetry_progress));
    let dest_dir = cfg.shared_root.read().unwrap().clone();
    let mut saved_count = 0usize;
    let mut total_bytes = 0u64;

    for (index, item) in items.iter().enumerate() {
        {
            let mut p = progress.lock().unwrap();
            if p.cancel {
                return write_resp(writer, 409, "Conflict", "text/plain", b"Save to PC cancelled.", &[]);
            }
            p.name = item.safe_filename();
            p.index = index + 1;
            p.bytes = 0;
            p.total = None;
            p.item_start = Instant::now();
            p.state = "preparing";
        }
        let target = item.iphone_download_target();
        let (mut upstream, expected_len) = match open_iphone_get(cfg, device_id, pin, &target) {
            Ok(pair) => pair,
            Err(e) => {
                return write_resp(
                    writer,
                    502,
                    "Bad Gateway",
                    "text/plain; charset=utf-8",
                    e.as_bytes(),
                    &[],
                );
            }
        };
        {
            let mut p = progress.lock().unwrap();
            p.total = expected_len;
            p.item_start = Instant::now();
            p.state = "copying";
        }
        let stage_id = generate_hex_id().unwrap_or_else(|_| "tmp".into());
        let stage_path = dest_dir.join(format!(".NX-usb-save-{stage_id}"));
        let mut out_file = match File::create(&stage_path) {
            Ok(f) => f,
            Err(e) => {
                return write_resp(
                    writer,
                    500,
                    "Internal Server Error",
                    "text/plain; charset=utf-8",
                    format!("Could not create file in PC folder: {e}").as_bytes(),
                    &[],
                );
            }
        };

        let mut written = 0u64;
        let mut buf = vec![0u8; SPLICE_BUF];
        let copy_res: io::Result<()> = (|| {
            loop {
                if progress.lock().unwrap().cancel { return Err(io::Error::new(io::ErrorKind::Interrupted, "Cancelled")); }
                let to_read = match expected_len {
                    Some(exp) => {
                        let rem = exp.saturating_sub(written);
                        if rem == 0 {
                            break;
                        }
                        buf.len().min(rem as usize)
                    }
                    None => buf.len(),
                };
                let n = upstream.read(&mut buf[..to_read])?;
                if n == 0 {
                    break;
                }
                out_file.write_all(&buf[..n])?;
                written += n as u64;
                progress.lock().unwrap().bytes = written;
            }
            out_file.sync_all()?;
            if progress.lock().unwrap().cancel { return Err(io::Error::new(io::ErrorKind::Interrupted, "Cancelled")); }
            Ok(())
        })();
        drop(out_file);

        if let Err(e) = copy_res {
            let _ = fs::remove_file(&stage_path);
            if progress.lock().unwrap().cancel {
                return write_resp(writer, 409, "Conflict", "text/plain", b"Save to PC cancelled.", &[]);
            }
            return write_resp(
                writer,
                502,
                "Bad Gateway",
                "text/plain; charset=utf-8",
                format!("USB transfer interrupted: {e}").as_bytes(),
                &[],
            );
        }
        if let Some(exp) = expected_len {
            if written != exp {
                let _ = fs::remove_file(&stage_path);
                return write_resp(
                    writer,
                    502,
                    "Bad Gateway",
                    "text/plain; charset=utf-8",
                    b"Incomplete file received over USB.",
                    &[],
                );
            }
        }

        let final_path = unique_dest_path(&dest_dir, &item.safe_filename());
        if let Err(e) = fs::rename(&stage_path, &final_path) {
            let _ = fs::remove_file(&stage_path);
            return write_resp(
                writer,
                500,
                "Internal Server Error",
                "text/plain; charset=utf-8",
                format!("Could not finalize saved file: {e}").as_bytes(),
                &[],
            );
        }
        saved_count += 1;
        total_bytes += written;
    }

    progress.lock().unwrap().state = "done";
    let json = format!(
        "{{\"ok\":true,\"saved\":{},\"bytes\":{},\"destination\":{}}}",
        saved_count,
        total_bytes,
        json_escape(&strip_verbatim_prefix(&dest_dir))
    );
    write_resp(
        writer,
        200,
        "OK",
        "application/json; charset=utf-8",
        json.as_bytes(),
        &[],
    )
}

/// Streams a valid PKWARE Store ZIP (Method 0 + UTF-8 + Data Descriptor) directly over HTTP
/// with chunked transfer encoding and constant RAM.
fn handle_download_zip(
    head: &HttpRequestHead,
    reader: &mut BufReader<TcpStream>,
    writer: &mut TcpStream,
    cfg: &Arc<UsbBridgeConfig>,
    status: &Arc<RwLock<UsbStatusSnapshot>>,
    pin: &str,
) -> io::Result<()> {
    let body = read_small_body(reader, head)?;
    let Some(device_id) = current_connected_device(status) else {
        return write_resp(
            writer,
            503,
            "Service Unavailable",
            "text/plain; charset=utf-8",
            b"NewExplorer on the iPhone is not connected.",
            &[],
        );
    };
    let items = match parse_pull_items(&String::from_utf8_lossy(&body)) {
        Ok(list) if !list.is_empty() => list,
        _ => {
            return write_resp(
                writer,
                400,
                "Bad Request",
                "text/plain; charset=utf-8",
                b"No items selected.",
                &[],
            );
        }
    };

    // Send HTTP headers with Transfer-Encoding: chunked so we never buffer the ZIP in RAM.
    let hdr = "HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\nContent-Disposition: attachment; filename=\"NewExplorer-USB.zip\"\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n";
    writer.write_all(hdr.as_bytes())?;

    struct ChunkWriter<'a> {
        inner: &'a mut TcpStream,
        written: u64,
    }
    impl<'a> ChunkWriter<'a> {
        fn send(&mut self, data: &[u8]) -> io::Result<()> {
            if data.is_empty() {
                return Ok(());
            }
            let prefix = format!("{:x}\r\n", data.len());
            self.inner.write_all(prefix.as_bytes())?;
            self.inner.write_all(data)?;
            self.inner.write_all(b"\r\n")?;
            self.written += data.len() as u64;
            Ok(())
        }
        fn finish(self) -> io::Result<()> {
            self.inner.write_all(b"0\r\n\r\n")?;
            self.inner.flush()
        }
    }

    struct CdEntry {
        name: Vec<u8>,
        crc: u32,
        size: u32,
        offset: u32,
    }

    let mut cw = ChunkWriter {
        inner: writer,
        written: 0,
    };
    let mut cd_entries: Vec<CdEntry> = Vec::new();
    let mut used_names: HashMap<String, usize> = HashMap::new();
    let mut buf = vec![0u8; 64 * 1024];

    for item in &items {
        let Ok((mut upstream, expected_len)) =
            open_iphone_get(cfg, device_id, pin, &item.iphone_download_target())
        else {
            continue;
        };
        let raw_name = item.safe_filename();
        let unique_name = {
            let count = used_names.entry(raw_name.to_lowercase()).or_insert(0);
            *count += 1;
            if *count == 1 {
                raw_name
            } else {
                match raw_name.rsplit_once('.') {
                    Some((s, e)) => format!("{s} ({}).{e}", *count - 1),
                    None => format!("{raw_name} ({})", *count - 1),
                }
            }
        };
        let name_bytes = unique_name.into_bytes();
        let local_offset = cw.written as u32;

        // Local File Header (flags: bit 3 data descriptor + bit 11 UTF-8 = 0x0808, method 0 store).
        let mut lfh = Vec::with_capacity(30 + name_bytes.len());
        lfh.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
        lfh.extend_from_slice(&20u16.to_le_bytes()); // version needed: 2.0
        lfh.extend_from_slice(&0x0808u16.to_le_bytes());
        lfh.extend_from_slice(&0u16.to_le_bytes()); // method: store
        lfh.extend_from_slice(&0u16.to_le_bytes()); // mod time
        lfh.extend_from_slice(&0u16.to_le_bytes()); // mod date
        lfh.extend_from_slice(&0u32.to_le_bytes()); // crc32 in descriptor
        lfh.extend_from_slice(&0u32.to_le_bytes()); // comp size in descriptor
        lfh.extend_from_slice(&0u32.to_le_bytes()); // uncomp size in descriptor
        lfh.extend_from_slice(&(name_bytes.len() as u16).to_le_bytes());
        lfh.extend_from_slice(&0u16.to_le_bytes()); // extra len
        lfh.extend_from_slice(&name_bytes);
        cw.send(&lfh)?;

        let mut crc = Crc32::new();
        let mut file_size = 0u64;
        loop {
            let to_read = match expected_len {
                Some(exp) => {
                    let rem = exp.saturating_sub(file_size);
                    if rem == 0 {
                        break;
                    }
                    buf.len().min(rem as usize)
                }
                None => buf.len(),
            };
            let n = upstream.read(&mut buf[..to_read])?;
            if n == 0 {
                break;
            }
            crc.update(&buf[..n]);
            cw.send(&buf[..n])?;
            file_size += n as u64;
        }
        let crc_val = crc.finalize();
        let size32 = file_size as u32;

        // Data Descriptor (16 bytes).
        let mut dd = Vec::with_capacity(16);
        dd.extend_from_slice(&0x0807_4b50u32.to_le_bytes());
        dd.extend_from_slice(&crc_val.to_le_bytes());
        dd.extend_from_slice(&size32.to_le_bytes());
        dd.extend_from_slice(&size32.to_le_bytes());
        cw.send(&dd)?;

        cd_entries.push(CdEntry {
            name: name_bytes,
            crc: crc_val,
            size: size32,
            offset: local_offset,
        });
    }

    // Central Directory + End of Central Directory.
    let cd_start = cw.written as u32;
    let mut cd = Vec::new();
    for e in &cd_entries {
        cd.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
        cd.extend_from_slice(&20u16.to_le_bytes()); // version made by
        cd.extend_from_slice(&20u16.to_le_bytes()); // version needed
        cd.extend_from_slice(&0x0808u16.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes()); // method: store
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&e.crc.to_le_bytes());
        cd.extend_from_slice(&e.size.to_le_bytes());
        cd.extend_from_slice(&e.size.to_le_bytes());
        cd.extend_from_slice(&(e.name.len() as u16).to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes()); // extra len
        cd.extend_from_slice(&0u16.to_le_bytes()); // comment len
        cd.extend_from_slice(&0u16.to_le_bytes()); // disk start
        cd.extend_from_slice(&0u16.to_le_bytes()); // internal attrs
        cd.extend_from_slice(&0u32.to_le_bytes()); // external attrs
        cd.extend_from_slice(&e.offset.to_le_bytes());
        cd.extend_from_slice(&e.name);
    }
    let cd_size = cd.len() as u32;
    cw.send(&cd)?;

    let mut eocd = Vec::with_capacity(22);
    eocd.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
    eocd.extend_from_slice(&0u16.to_le_bytes());
    eocd.extend_from_slice(&0u16.to_le_bytes());
    eocd.extend_from_slice(&(cd_entries.len() as u16).to_le_bytes());
    eocd.extend_from_slice(&(cd_entries.len() as u16).to_le_bytes());
    eocd.extend_from_slice(&cd_size.to_le_bytes());
    eocd.extend_from_slice(&cd_start.to_le_bytes());
    eocd.extend_from_slice(&0u16.to_le_bytes());
    cw.send(&eocd)?;
    cw.finish()
}

fn encode_query_component(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for &b in raw.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            use std::fmt::Write as _;
            let _ = write!(out, "%{b:02X}");
        }
    }
    out
}

fn write_resp(
    writer: &mut TcpStream,
    code: u16,
    reason: &str,
    content_type: &str,
    body: &[u8],
    extra: &[(&str, &str)],
) -> io::Result<()> {
    let mut hdr = format!(
        "HTTP/1.1 {code} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n",
        body.len()
    );
    for (k, v) in extra {
        hdr.push_str(&format!("{k}: {v}\r\n"));
    }
    hdr.push_str("\r\n");
    writer.write_all(hdr.as_bytes())?;
    writer.write_all(body)?;
    writer.flush()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::server::{AuthMode, CompanionServer, ServerConfig};

    fn http_call(
        addr: SocketAddr,
        method: &str,
        target: &str,
        headers: &[(&str, &str)],
        body: &[u8],
    ) -> (u16, Vec<u8>) {
        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let mut req = format!("{method} {target} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n");
        for (k, v) in headers {
            req.push_str(&format!("{k}: {v}\r\n"));
        }
        if !body.is_empty() || matches!(method, "POST" | "PUT") {
            req.push_str(&format!("Content-Length: {}\r\n", body.len()));
        }
        req.push_str("\r\n");
        s.write_all(req.as_bytes()).unwrap();
        if !body.is_empty() {
            s.write_all(body).unwrap();
        }
        s.flush().unwrap();
        let mut raw = Vec::new();
        s.read_to_end(&mut raw).unwrap();
        let sep = raw.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
        let hdr_str = String::from_utf8_lossy(&raw[..sep]);
        let code = hdr_str
            .lines()
            .next()
            .unwrap()
            .split_whitespace()
            .nth(1)
            .unwrap()
            .parse::<u16>()
            .unwrap();
        let body_raw = &raw[sep + 4..];
        if hdr_str.to_ascii_lowercase().contains("transfer-encoding: chunked") {
            let mut decoded = Vec::new();
            let mut cursor = body_raw;
            while let Some(pos) = cursor.windows(2).position(|w| w == b"\r\n") {
                let len_str = String::from_utf8_lossy(&cursor[..pos]);
                let sz = usize::from_str_radix(len_str.trim(), 16).unwrap_or(0);
                cursor = &cursor[pos + 2..];
                if sz == 0 {
                    break;
                }
                decoded.extend_from_slice(&cursor[..sz]);
                cursor = &cursor[sz + 2..];
            }
            (code, decoded)
        } else {
            (code, body_raw.to_vec())
        }
    }

    /// GET with an explicit Host header; returns the raw response head and body as text.
    fn raw_ui_get(addr: SocketAddr, host: &str, target: &str) -> String {
        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let req = format!("GET {target} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n");
        s.write_all(req.as_bytes()).unwrap();
        let mut raw = Vec::new();
        s.read_to_end(&mut raw).unwrap();
        String::from_utf8_lossy(&raw).to_string()
    }

    #[test]
    fn usb_bridge_proxy_save_to_pc_zip_and_reverse_tunnel_work_end_to_end() {
        let dir = std::env::temp_dir().join(format!("nx-usb-test-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("pc-file.txt"), b"Hello from Windows PC over USB!").unwrap();

        // 1. Start local Companion WebDAV server.
        let shared_root = Arc::new(RwLock::new(dir.clone()));
        let bridge_root = shared_root.clone();
        let phone_transfers: SharedPhoneTransfers = Default::default();
        let phone_tunnels = crate::phone_tunnel::PhoneTunnels::new();
        let dav_cfg = ServerConfig {
            phone_transfers: phone_transfers.clone(),
            root: shared_root.clone(),
            hostname: "TEST-WIN-PC".to_string(),
            auth: AuthMode::Token("REVTOK".to_string()),
            fast_extensions: true,
            max_streams: 4,
            lan_enabled: Arc::new(AtomicBool::new(true)),
            thumbnails: false,
            self_update: None,
            tls: None,
            phone_tunnels: phone_tunnels.clone(),
        };
        let dav_srv = CompanionServer::bind("127.0.0.1:0", dav_cfg).unwrap();
        let dav_addr = dav_srv.local_addr();
        let dav_stop = dav_srv.shutdown_handle();
        thread::spawn(move || {
            let _ = dav_srv.serve();
        });

        // 2. Start a mock iPhone USB HTTP server on an ephemeral loopback port.
        let mock_iphone_listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let mock_iphone_port = mock_iphone_listener.local_addr().unwrap().port();
        let mock_stop = Arc::new(AtomicBool::new(false));
        let mock_stop_c = mock_stop.clone();
        let sample_payload: Vec<u8> = (0..131_072).map(|i| (i % 251) as u8).collect();
        let sample_payload_c = sample_payload.clone();
        thread::spawn(move || {
            let _ = mock_iphone_listener.set_nonblocking(true);
            while !mock_stop_c.load(Ordering::Relaxed) {
                match mock_iphone_listener.accept() {
                    Ok((mut s, _)) => {
                        let payload = sample_payload_c.clone();
                        thread::spawn(move || {
                            let mut reader = BufReader::new(s.try_clone().unwrap());
                            let Ok(Some(head)) = read_request_head(&mut reader) else {
                                return;
                            };
                            let _ = read_small_body(&mut reader, &head);
                            if head.path == "/_nx_usb/ping" {
                                let _ = write_resp(
                                    &mut s,
                                    200,
                                    "OK",
                                    "application/json",
                                    b"{\"app\":\"NewExplorer\",\"version\":\"1.0.39\",\"requires_pin\":true}",
                                    &[],
                                );
                            } else if head.header("x-nx-pin") != Some("654321")
                                && head.header("authorization") != Some("Basic dXNlcjo2NTQzMjE=")
                            {
                                let _ = write_resp(&mut s, 401, "Unauthorized", "text/plain", b"Bad PIN", &[]);
                            } else if head.path.starts_with("/dav") {
                                // Echo the link prefix the Companion asked for.
                                let base = head.header("x-nx-dav-base").unwrap_or("").to_string();
                                let _ = write_resp(&mut s, 207, "Multi-Status", "application/xml", base.as_bytes(), &[]);
                            } else if head.path == "/_nx_usb/files/download" {
                                let _ = write_resp(
                                    &mut s,
                                    200,
                                    "application/octet-stream",
                                    "application/octet-stream",
                                    &payload,
                                    &[],
                                );
                            } else {
                                let _ = write_resp(&mut s, 200, "OK", "application/json", b"{\"ok\":true}", &[]);
                            }
                        });
                    }
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(10));
                    }
                    Err(_) => break,
                }
            }
        });

        // 3. Start a mock iPhone reverse-tunnel listener on an ephemeral loopback port.
        let mock_rev_listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let mock_rev_port = mock_rev_listener.local_addr().unwrap().port();

        // 4. Launch UsbBridge pointing at both loopback ports!
        let lan_switch = Arc::new(AtomicBool::new(true));
        let app_cfg = Arc::new(RwLock::new(AppConfig {
            shared_root: dir.clone(),
            lan_enabled: true,
            lan_port: dav_addr.port(),
            ui_port: 0,
            lan_token: "REVTOK".to_string(),
        }));
        let bridge = UsbBridge::start(
            "127.0.0.1:0",
            UsbBridgeConfig {
                phone_transfers,
                transport: UsbTransport::Loopback {
                    host: "127.0.0.1".to_string(),
                    iphone_port: mock_iphone_port,
                    reverse_port: mock_rev_port,
                },
                local_dav_addr: dav_addr,
                reverse_token: "REVTOK".to_string(),
                hostname: "TEST-WIN-PC".to_string(),
                shared_root,
                config_path: None,
                app_config: app_cfg,
                lan_url: format!("http://127.0.0.1:{}", dav_addr.port()),
                lan_token: "REVTOK".to_string(),
                lan_fingerprint: String::new(),
                lan_enabled: lan_switch.clone(),
                phone_tunnels: phone_tunnels.clone(),
            },
        )
        .unwrap();
        let ui_addr = bridge.ui_addr();

        // Wait until watcher detects the mock iPhone as connected.
        for _ in 0..40 {
            if bridge.status_snapshot().state == "connected" {
                break;
            }
            thread::sleep(Duration::from_millis(50));
        }
        assert_eq!(bridge.status_snapshot().state, "connected");

        // Verify reverse tunnel accepts a standby connection, sends greeting, and proxies Companion!
        let (mut rev_conn, _) = mock_rev_listener.accept().unwrap();
        rev_conn.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut greet_reader = BufReader::new(rev_conn.try_clone().unwrap());
        let mut greeting = String::new();
        greet_reader.read_line(&mut greeting).unwrap();
        assert!(greeting.starts_with("NX-REV 1 "));
        assert!(greeting.trim_end().ends_with(" REVTOK"));

        // Trigger the reverse tunnel (0x01) and fetch /pc-file.txt over the spliced reverse pipe!
        rev_conn.write_all(&[0x01]).unwrap();
        rev_conn
            .write_all(b"GET /pc-file.txt HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer REVTOK\r\nConnection: close\r\n\r\n")
            .unwrap();
        rev_conn.flush().unwrap();
        let mut rev_resp = Vec::new();
        greet_reader.read_to_end(&mut rev_resp).unwrap();
        let rev_text = String::from_utf8_lossy(&rev_resp);
        assert!(rev_text.contains("200 OK"));
        assert!(rev_text.ends_with("Hello from Windows PC over USB!"));

        // Verify reverse tunnel handles keep-alive rotation cleanly (half-close without RST) across
        // 32 requests and immediately replenishes a fresh standby connection for request #33.
        let (mut rev_conn2, _) = mock_rev_listener.accept().unwrap();
        rev_conn2.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut reader2 = BufReader::new(rev_conn2.try_clone().unwrap());
        let mut g2 = String::new();
        reader2.read_line(&mut g2).unwrap();
        assert!(g2.starts_with("NX-REV 1 "));
        rev_conn2.write_all(&[0x01]).unwrap();
        for i in 1..=crate::server::MAX_KEEPALIVE_REQUESTS {
            rev_conn2
                .write_all(b"GET /pc-file.txt HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer REVTOK\r\nConnection: keep-alive\r\n\r\n")
                .unwrap();
            rev_conn2.flush().unwrap();
            let mut cl = 0usize;
            let mut saw_close = false;
            loop {
                let mut line = String::new();
                let n = reader2.read_line(&mut line).unwrap();
                assert!(n > 0, "Unexpected EOF over reverse tunnel on request {i}");
                if line == "\r\n" || line == "\n" {
                    break;
                }
                let lower = line.to_ascii_lowercase();
                if let Some(v) = lower.strip_prefix("content-length:") {
                    cl = v.trim().parse().unwrap();
                }
                if lower.starts_with("connection:") && lower.contains("close") {
                    saw_close = true;
                }
            }
            let mut body = vec![0u8; cl];
            reader2.read_exact(&mut body).unwrap();
            assert_eq!(body, b"Hello from Windows PC over USB!");
            if i == crate::server::MAX_KEEPALIVE_REQUESTS {
                assert!(saw_close, "Expected Connection: close on rotated reverse tunnel request {i}");
            }
        }
        let mut eof_probe = [0u8; 1];
        assert_eq!(reader2.read(&mut eof_probe).unwrap(), 0);

        // The dashboard only works for its own pages: no cookie, a foreign host name or another
        // website's origin are refused before anything happens.
        let page = raw_ui_get(ui_addr, &format!("127.0.0.1:{}", ui_addr.port()), "/");
        assert!(page.starts_with("HTTP/1.1 200"));
        let cookie = page
            .lines()
            .find_map(|l| l.strip_prefix("Set-Cookie: "))
            .map(|v| v.split(';').next().unwrap().to_string())
            .expect("dashboard sets its session cookie");
        assert!(page.contains("HttpOnly") && page.contains("SameSite=Strict"));
        let session = ("Cookie", cookie.as_str());
        let (code, _) = http_call(ui_addr, "GET", "/_nx_ui/status", &[], b"");
        assert_eq!(code, 403, "status (which holds the LAN token) needs the dashboard cookie");
        // The WebDAV server stores the canonical root (/private/var on macOS, \\?\C:\ on Windows), so compare
        // with what it holds before the attempt.
        let root_before = bridge_root.read().unwrap().clone();
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/config", &[("Content-Type", "text/plain")], br#"{"shared_root":"/"}"#);
        assert_eq!(code, 403, "another website can't change the shared folder");
        assert_eq!(*bridge_root.read().unwrap(), root_before);
        let (code, _) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session, ("Origin", "https://evil.example")], b"");
        assert_eq!(code, 403);
        let (code, _) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session, ("Sec-Fetch-Site", "cross-site")], b"");
        assert_eq!(code, 403);
        let rebound = raw_ui_get(ui_addr, &format!("evil.example:{}", ui_addr.port()), "/_nx_ui/status");
        assert!(rebound.starts_with("HTTP/1.1 403"), "DNS rebinding (foreign Host) is refused");
        let (code, _) = http_call(ui_addr, "GET", "/_nx_ui/browse-pc", &[], b"");
        assert_eq!(code, 403);

        // The PIN is checked with the iPhone, kept by the Companion and added to proxied requests.
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/pin", &[session], br#"{"pin":"000 000"}"#);
        assert_eq!(code, 401);
        let (code, _) = http_call(ui_addr, "GET", "/api/iphone/_nx_usb/files/download?root=app_files&path=/a.bin", &[session], b"");
        assert_eq!(code, 401);
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/pin", &[session], br#"{"pin":"654 321"}"#);
        assert_eq!(code, 200);
        let (code, st_body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
        assert_eq!(code, 200);
        assert!(String::from_utf8_lossy(&st_body).contains("\"pin_set\":true"));
        let (code, data) = http_call(ui_addr, "GET", "/api/iphone/_nx_usb/files/download?root=app_files&path=/a.bin", &[session], b"");
        assert_eq!(code, 200);
        assert_eq!(data, sample_payload);
        // The WebDAV mount never borrows the dashboard's PIN.
        let (code, _) = http_call(ui_addr, "PROPFIND", "/iphone/dav/app_files/", &[session], b"");
        assert_eq!(code, 401);
        // WebDAV apps sign in with any user name and the PIN as password, and get links under /iphone/dav/.
        let (code, base) = http_call(
            ui_addr,
            "PROPFIND",
            "/iphone/dav/app_files/",
            &[("Authorization", "Basic dXNlcjo2NTQzMjE="), ("X-NX-DAV-Base", "/evil")],
            b"",
        );
        assert_eq!(code, 207);
        assert_eq!(String::from_utf8_lossy(&base), "/iphone");

        // Verify /_nx_ui/save-from-iphone pulls file directly to PC disk & preserves existing files.
        let pull_json = br#"{"items":[{"kind":"file","root":"app_files","path":"/a.bin","name":"pulled.bin"}]}"#;
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/save-from-iphone", &[session], pull_json);
        assert_eq!(code, 200);
        assert_eq!(fs::read(dir.join("pulled.bin")).unwrap(), sample_payload);
        // Pulling again must auto-rename to pulled (1).bin without clobbering!
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/save-from-iphone", &[session], pull_json);
        assert_eq!(code, 200);
        assert_eq!(fs::read(dir.join("pulled (1).bin")).unwrap(), sample_payload);

        // Verify /_nx_ui/download-zip streams a valid PKZIP containing pulled.bin!
        let (code, zip_bytes) = http_call(ui_addr, "POST", "/_nx_ui/download-zip", &[session], pull_json);
        assert_eq!(code, 200);
        assert!(zip_bytes.starts_with(&0x0403_4b50u32.to_le_bytes()));
        assert!(zip_bytes.windows(10).any(|w| w == b"pulled.bin"));
        assert!(zip_bytes.len() > sample_payload.len());

        // Locking forgets the PIN.
        let (code, _) = http_call(ui_addr, "DELETE", "/_nx_ui/pin", &[session], b"");
        assert_eq!(code, 200);
        let (code, _) = http_call(ui_addr, "GET", "/api/iphone/_nx_usb/files/download?root=app_files&path=/a.bin", &[session], b"");
        assert_eq!(code, 401);

        // "Share over Wi-Fi" is a real switch, saved and shared with the file server.
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/config", &[session, ("Content-Type", "application/json")], br#"{"lan_enabled":false}"#);
        assert_eq!(code, 200);
        assert!(!lan_switch.load(Ordering::SeqCst));
        let (_, st_body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
        assert!(String::from_utf8_lossy(&st_body).contains("\"lan_enabled\":false"));

        // Verify /_nx_ui/health and /_nx_ui/status.
        assert!(is_existing_instance_running(ui_addr.port()));
        let (code, st_body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
        assert_eq!(code, 200);
        assert!(String::from_utf8_lossy(&st_body).contains("\"usb_state\":\"connected\""));
        let _ = bridge.reverse_ready_count();

        bridge.shutdown_handle().store(true, Ordering::SeqCst);
        mock_stop.store(true, Ordering::SeqCst);
        dav_stop.store(true, Ordering::SeqCst);
        let _ = fs::remove_dir_all(&dir);
    }

    /// A stand-in iPhone with no cable: it keeps `count` connections waiting at the Wi-Fi server and
    /// passes each one, when asked, to its own server at `phone_server`.
    fn keep_wifi_links(server: SocketAddr, phone_server: SocketAddr, token: &'static str, count: usize, stop: Arc<AtomicBool>) {
        for _ in 0..count {
            let stop = stop.clone();
            thread::spawn(move || {
                while !stop.load(Ordering::Relaxed) {
                    let Ok(mut s) = TcpStream::connect(server) else {
                        thread::sleep(Duration::from_millis(50));
                        continue;
                    };
                    let req = format!(
                        "POST /_nx/v1/phone-tunnel HTTP/1.1\r\nHost: pc\r\nAuthorization: Bearer {token}\r\nX-NX-Phone-Id: test-phone\r\nX-NX-Phone-Name: Test%20iPhone\r\nX-NX-Phone-Version: 1.0.50\r\nContent-Length: 0\r\n\r\n"
                    );
                    if s.write_all(req.as_bytes()).is_err() {
                        continue;
                    }
                    let mut head = Vec::new();
                    let mut byte = [0u8; 1];
                    while !head.ends_with(b"\r\n\r\n") {
                        if s.read(&mut byte).unwrap_or(0) == 0 {
                            break;
                        }
                        head.push(byte[0]);
                    }
                    if !head.starts_with(b"HTTP/1.1 200") {
                        thread::sleep(Duration::from_millis(100));
                        continue;
                    }
                    if s.read(&mut byte).unwrap_or(0) == 0 || byte[0] != b'G' {
                        continue;
                    }
                    let Ok(upstream) = TcpStream::connect(phone_server) else {
                        let _ = s.write_all(b"N");
                        continue;
                    };
                    let _ = s.write_all(b"K");
                    let mut up_r = upstream.try_clone().unwrap();
                    let mut up_w = upstream;
                    let mut pc_r = s.try_clone().unwrap();
                    let mut pc_w = s;
                    let t = thread::spawn(move || {
                        let _ = io::copy(&mut pc_r, &mut up_w);
                        let _ = up_w.shutdown(std::net::Shutdown::Write);
                    });
                    let _ = io::copy(&mut up_r, &mut pc_w);
                    let _ = pc_w.shutdown(std::net::Shutdown::Both);
                    let _ = t.join();
                }
            });
        }
    }

    #[test]
    fn dashboard_reaches_the_iphone_over_wifi_without_a_cable() {
        let dir = std::env::temp_dir().join(format!("nx-wifi-test-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let shared_root = Arc::new(RwLock::new(dir.clone()));
        let phone_tunnels = crate::phone_tunnel::PhoneTunnels::new();
        let lan_switch = Arc::new(AtomicBool::new(true));
        let dav_srv = CompanionServer::bind(
            "127.0.0.1:0",
            ServerConfig {
                phone_transfers: Default::default(),
                root: shared_root.clone(),
                hostname: "TEST-WIN-PC".to_string(),
                auth: AuthMode::Token("WIFITOK".to_string()),
                fast_extensions: true,
                max_streams: 4,
                lan_enabled: lan_switch.clone(),
                thumbnails: false,
                self_update: None,
                tls: None,
                phone_tunnels: phone_tunnels.clone(),
            },
        )
        .unwrap();
        let dav_addr = dav_srv.local_addr();
        let dav_stop = dav_srv.shutdown_handle();
        thread::spawn(move || {
            let _ = dav_srv.serve();
        });

        // The iPhone's own server: checks the PIN and lists one place.
        let phone_listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let phone_addr = phone_listener.local_addr().unwrap();
        thread::spawn(move || {
            for stream in phone_listener.incoming() {
                let Ok(mut s) = stream else { break };
                thread::spawn(move || {
                    let mut reader = BufReader::new(s.try_clone().unwrap());
                    let Ok(Some(head)) = read_request_head(&mut reader) else { return };
                    let _ = read_small_body(&mut reader, &head);
                    if head.header("x-nx-pin") != Some("2468") {
                        let _ = write_resp(&mut s, 401, "Unauthorized", "text/plain", b"PIN", &[]);
                    } else if head.path == "/_nx_usb/roots" {
                        let _ = write_resp(&mut s, 200, "OK", "application/json", b"{\"roots\":[{\"id\":\"app_files\",\"name\":\"App files\"}]}", &[]);
                    } else {
                        let _ = write_resp(&mut s, 404, "Not Found", "text/plain", b"", &[]);
                    }
                });
            }
        });

        // No cable: the "USB" port has nothing listening, so only Wi-Fi can reach the iPhone.
        let closed_port = {
            let l = TcpListener::bind("127.0.0.1:0").unwrap();
            l.local_addr().unwrap().port()
        };
        let bridge = UsbBridge::start(
            "127.0.0.1:0",
            UsbBridgeConfig {
                phone_transfers: Default::default(),
                transport: UsbTransport::Loopback {
                    host: "127.0.0.1".to_string(),
                    iphone_port: closed_port,
                    reverse_port: closed_port,
                },
                local_dav_addr: dav_addr,
                reverse_token: "WIFITOK".to_string(),
                hostname: "TEST-WIN-PC".to_string(),
                shared_root,
                config_path: None,
                app_config: Arc::new(RwLock::new(AppConfig {
                    shared_root: dir.clone(),
                    lan_enabled: true,
                    lan_port: dav_addr.port(),
                    ui_port: 0,
                    lan_token: "WIFITOK".to_string(),
                })),
                lan_url: format!("http://127.0.0.1:{}", dav_addr.port()),
                lan_token: "WIFITOK".to_string(),
                lan_fingerprint: String::new(),
                lan_enabled: lan_switch,
                phone_tunnels: phone_tunnels.clone(),
            },
        )
        .unwrap();
        let ui_addr = bridge.ui_addr();
        let page = raw_ui_get(ui_addr, &format!("127.0.0.1:{}", ui_addr.port()), "/");
        let cookie = page
            .lines()
            .find_map(|l| l.strip_prefix("Set-Cookie: "))
            .map(|v| v.split(';').next().unwrap().to_string())
            .unwrap();
        let session = ("Cookie", cookie.as_str());

        // A wrong token can't leave connections here.
        let mut intruder = TcpStream::connect(dav_addr).unwrap();
        intruder.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        intruder
            .write_all(b"POST /_nx/v1/phone-tunnel HTTP/1.1\r\nHost: pc\r\nAuthorization: Bearer nope\r\nX-NX-Phone-Id: x\r\nContent-Length: 0\r\n\r\n")
            .unwrap();
        let mut answer = String::new();
        let _ = BufReader::new(intruder).read_line(&mut answer);
        assert!(answer.starts_with("HTTP/1.1 401"), "{answer}");
        assert_eq!(phone_tunnels.present_count(), 0);

        let stop = Arc::new(AtomicBool::new(false));
        keep_wifi_links(dav_addr, phone_addr, "WIFITOK", 3, stop.clone());
        let mut status = String::new();
        for _ in 0..80 {
            let (_, body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
            status = String::from_utf8_lossy(&body).to_string();
            if status.contains("\"link\":\"wifi\"") {
                break;
            }
            thread::sleep(Duration::from_millis(100));
        }
        assert!(status.contains("\"usb_state\":\"connected\""), "{status}");
        assert!(status.contains("\"link\":\"wifi\""), "{status}");
        assert!(status.contains("\"wifi_phones\":1"), "{status}");
        assert!(status.contains("\"iphone_version\":\"1.0.50\""), "{status}");

        // The PIN is checked on the iPhone over Wi-Fi, then the dashboard browses it.
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/pin", &[session], b"{\"pin\":\"1111\"}");
        assert_eq!(code, 401);
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/pin", &[session], b"{\"pin\":\"2468\"}");
        assert_eq!(code, 200);
        for _ in 0..5 {
            let (code, body) = http_call(ui_addr, "GET", "/api/iphone/_nx_usb/roots", &[session], b"");
            assert_eq!(code, 200);
            assert!(String::from_utf8_lossy(&body).contains("App files"));
        }

        stop.store(true, Ordering::SeqCst);
        dav_stop.store(true, Ordering::SeqCst);
        let _ = fs::remove_dir_all(&dir);
    }
}
