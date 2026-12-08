//! Multi-threaded HTTP/1.1 keep-alive RFC 4918 WebDAV + `/_nx/v1/*` Fast Companion server.

use std::fs::{self, File, OpenOptions};
use std::io::{self, BufReader, Read, Seek, SeekFrom, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, RwLock};
use std::thread;
use std::time::{Duration, SystemTime};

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

#[derive(Clone)]
pub struct ServerConfig {
    pub root: Arc<RwLock<PathBuf>>,
    pub hostname: String,
    pub auth: AuthMode,
    pub fast_extensions: bool,
    pub max_streams: usize,
}

impl ServerConfig {
    pub fn current_root(&self) -> PathBuf {
        self.root.read().unwrap().clone()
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
        })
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
                    let config = self.config.clone();
                    let uploads = self.uploads.clone();
                    thread::spawn(move || {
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

fn handle_connection(
    stream: TcpStream,
    config: Arc<ServerConfig>,
    uploads: Arc<UploadManager>,
) -> io::Result<()> {
    let _ = stream.set_nodelay(true);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(90)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(90)));

    let mut writer = stream.try_clone()?;
    let mut reader = BufReader::with_capacity(64 * 1024, stream);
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

        let (cont, payload_bytes) =
            dispatch_request(&head, &mut reader, &mut writer, &config, &uploads, keep_alive)?;
        bytes_transferred = bytes_transferred.saturating_add(payload_bytes);
        if !cont || !keep_alive {
            break;
        }
    }
    Ok(())
}

fn is_authorized(head: &HttpRequestHead, mode: &AuthMode) -> bool {
    match mode {
        AuthMode::Anonymous => true,
        AuthMode::Token(expected) => {
            if let Some(auth) = head.header("authorization") {
                if let Some(bearer) = strip_prefix_ignore_ascii_case(auth.trim(), "bearer ") {
                    if constant_time_eq(bearer.trim().as_bytes(), expected.as_bytes()) {
                        return true;
                    }
                }
                if let Some(b64) = strip_prefix_ignore_ascii_case(auth.trim(), "basic ") {
                    if let Some(decoded) = base64_decode(b64.trim()) {
                        if let Ok(pair) = String::from_utf8(decoded) {
                            if let Some((_user, pass)) = pair.split_once(':') {
                                if constant_time_eq(pass.as_bytes(), expected.as_bytes()) {
                                    return true;
                                }
                            }
                        }
                    }
                }
            }
            if let Some(hdr) = head.header("x-newexplorer-token") {
                if constant_time_eq(hdr.trim().as_bytes(), expected.as_bytes()) {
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
    reader: &mut BufReader<TcpStream>,
    writer: &mut TcpStream,
    config: &ServerConfig,
    uploads: &UploadManager,
    keep_alive: bool,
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
        return handle_fast_api(head, reader, writer, config, uploads, keep_alive);
    }

    match head.method.as_str() {
        "OPTIONS" => {
            let _ = read_small_body(reader, head);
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
                extra.push((
                    "X-NewExplorer-Capabilities",
                    "fast-list,sha256,range-download,chunked-upload,search,measure",
                ));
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
    reader: &mut BufReader<TcpStream>,
    writer: &mut TcpStream,
    config: &ServerConfig,
    uploads: &UploadManager,
    keep_alive: bool,
) -> io::Result<(bool, u64)> {
    let sub = &head.path["/_nx/v1/".len()..];

    if head.method == "GET" && sub == "caps" {
        let _ = read_small_body(reader, head);
        let body = format!(
            "{{\"protocol\":1,\"version\":{},\"hostname\":{},\"root_name\":{},\"max_streams\":{},\"chunk_size\":{},\"features\":[\"fast-list\",\"sha256\",\"range-download\",\"chunked-upload\",\"search\",\"measure\"]}}",
            json_escape(COMPANION_VERSION),
            json_escape(&config.hostname),
            json_escape(&config.current_root_name()),
            config.max_streams,
            DEFAULT_UPLOAD_CHUNK_SIZE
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

fn handle_propfind(
    head: &HttpRequestHead,
    writer: &mut TcpStream,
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
    writer: &mut TcpStream,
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
    reader: &mut BufReader<TcpStream>,
    writer: &mut TcpStream,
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

fn write_fs_error(writer: &mut TcpStream, err: FsError, keep_alive: bool) -> io::Result<()> {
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
    writer: &mut TcpStream,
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
    use super::*;
    use crate::crypto::base64_encode;

    fn start_test_server(
        auth: AuthMode,
        fast_extensions: bool,
    ) -> (PathBuf, SocketAddr, Arc<AtomicBool>) {
        let dir = std::env::temp_dir().join(format!("nx-srv-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let cfg = ServerConfig {
            root: Arc::new(RwLock::new(dir.clone())),
            hostname: "test-pc".to_string(),
            auth,
            fast_extensions,
            max_streams: 4,
        };
        let server = CompanionServer::bind("127.0.0.1:0", cfg).unwrap();
        let addr = server.local_addr();
        let flag = server.shutdown_handle();
        thread::spawn(move || {
            let _ = server.serve();
        });
        (dir, addr, flag)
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
