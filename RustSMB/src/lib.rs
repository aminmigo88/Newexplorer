use std::ffi::{c_char, c_void, CStr, CString};
use std::fs::{File, OpenOptions};
use std::io::{Read, Write};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::Path;
use std::sync::OnceLock;
use std::time::{Duration, Instant, UNIX_EPOCH};

use smb2::{ClientConfig, Error, ErrorKind, NegotiatedParams, ReadAhead, SmbClient, Tree};
use tokio::runtime::{Builder, Runtime};
use tokio::sync::Mutex;

pub type NxSmbTraceCb = Option<extern "C" fn(*const c_char, *mut c_void)>;
pub type NxSmbProgressCb = Option<extern "C" fn(i64, i64, *mut c_void) -> bool>;

static ENGINE_VERSION: &[u8] = b"smb2 0.43.4\0";
static RUNTIME: OnceLock<Runtime> = OnceLock::new();

fn runtime() -> &'static Runtime {
    RUNTIME.get_or_init(|| {
        Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("nx-smb-rust")
            .enable_all()
            .build()
            .expect("Failed to create tokio runtime for RustSMB")
    })
}

struct SessionState {
    client: Option<SmbClient>,
    tree: Option<Tree>,
    share_name: Option<String>,
}

pub struct NxSmbClient {
    addr: String,
    username: String,
    domain: String,
    password: String,
    state: Mutex<SessionState>,
}

#[derive(Clone, Copy)]
struct CallbackCtx {
    trace_cb: NxSmbTraceCb,
    progress_cb: NxSmbProgressCb,
    user_ctx: *mut c_void,
}

// Safety: Swift bridges only thread-safe callback boxes and completes before the FFI call returns.
unsafe impl Send for CallbackCtx {}
unsafe impl Sync for CallbackCtx {}

impl CallbackCtx {
    fn emit_trace(&self, message: &str) {
        if let Some(cb) = self.trace_cb {
            if let Ok(cstr) = CString::new(message.replace('\0', " ")) {
                cb(cstr.as_ptr(), self.user_ctx);
            }
        }
    }

    fn report_progress(&self, bytes: i64, total: i64) -> bool {
        if let Some(cb) = self.progress_cb {
            cb(bytes, total, self.user_ctx)
        } else {
            true
        }
    }
}

fn write_error(err_buf: *mut c_char, err_len: usize, msg: &str) {
    if err_buf.is_null() || err_len == 0 {
        return;
    }
    let clean = msg.replace('\0', " ");
    let max_bytes = err_len - 1;
    let mut end = clean.len().min(max_bytes);
    while end > 0 && !clean.is_char_boundary(end) {
        end -= 1;
    }
    unsafe {
        std::ptr::copy_nonoverlapping(clean.as_ptr(), err_buf as *mut u8, end);
        *err_buf.add(end) = 0;
    }
}

unsafe fn read_cstr<'a>(ptr: *const c_char) -> Option<&'a str> {
    if ptr.is_null() {
        return None;
    }
    CStr::from_ptr(ptr).to_str().ok()
}

pub(crate) fn format_smb_addr(host: &str) -> String {
    let trimmed = host.trim();
    if trimmed.starts_with('[') {
        if trimmed.contains("]:") {
            trimmed.to_string()
        } else {
            format!("{trimmed}:445")
        }
    } else {
        let colons = trimmed.bytes().filter(|&b| b == b':').count();
        if colons == 1 {
            trimmed.to_string()
        } else if colons > 1 {
            format!("[{trimmed}]:445")
        } else {
            format!("{trimmed}:445")
        }
    }
}

pub(crate) fn split_domain_user(raw_user: &str) -> (String, String) {
    let trimmed = raw_user.trim();
    if let Some((dom, usr)) = trimmed.split_once('\\') {
        (dom.to_string(), usr.to_string())
    } else {
        (String::new(), trimmed.to_string())
    }
}

pub(crate) fn normalize_smb_path(path: &str) -> String {
    path.split('/')
        .filter(|segment| !segment.is_empty())
        .collect::<Vec<_>>()
        .join("/")
}

pub(crate) fn json_escape(input: &str) -> String {
    let mut out = String::with_capacity(input.len() + 2);
    out.push('"');
    for ch in input.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            '\x08' => out.push_str("\\b"),
            '\x0c' => out.push_str("\\f"),
            c if (c as u32) < 0x20 => {
                use std::fmt::Write as _;
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

pub(crate) fn error_kind_to_errno(kind: ErrorKind) -> i32 {
    match kind {
        ErrorKind::AuthRequired
        | ErrorKind::SigningRequired
        | ErrorKind::AccessDenied
        | ErrorKind::GuestSessionRefused
        | ErrorKind::SignatureInvalid
        | ErrorKind::NegotiateValidationFailed => libc::EACCES,
        ErrorKind::NotFound => libc::ENOENT,
        ErrorKind::AlreadyExists => libc::EEXIST,
        ErrorKind::SharingViolation => libc::EBUSY,
        ErrorKind::IsADirectory => libc::EISDIR,
        ErrorKind::NotADirectory => libc::ENOTDIR,
        ErrorKind::DiskFull => libc::ENOSPC,
        ErrorKind::ConnectionLost | ErrorKind::SessionExpired => libc::ENOTCONN,
        ErrorKind::TimedOut => libc::ETIMEDOUT,
        ErrorKind::Cancelled => libc::ECANCELED,
        ErrorKind::InvalidName | ErrorKind::InvalidData => libc::EINVAL,
        ErrorKind::Unsupported => libc::ENOTSUP,
        _ => libc::EIO,
    }
}

fn error_to_errno(err: &Error) -> i32 {
    error_kind_to_errno(err.kind())
}

fn is_connection_error(err: &Error) -> bool {
    matches!(
        err.kind(),
        ErrorKind::ConnectionLost | ErrorKind::SessionExpired | ErrorKind::TimedOut
    )
}

fn format_session_summary(params: Option<&NegotiatedParams>, share_encrypted: bool) -> String {
    match params {
        Some(p) => {
            let enc = if share_encrypted || p.cipher.is_some() {
                p.cipher
                    .map(|c| format!("{c:?}"))
                    .unwrap_or_else(|| "on".to_string())
            } else {
                "off".to_string()
            };
            let comp = if p.compression_supported { "on" } else { "off" };
            let sign = if p.signing_required {
                format!("{:?} (required)", p.signing_algorithm)
            } else {
                format!("{:?}", p.signing_algorithm)
            };
            format!(
                "engine=rust-smb2 0.43.4, dialect={}, max_read={}, max_write={}, signing={}, encryption={}, compression={}",
                p.dialect, p.max_read_size, p.max_write_size, sign, enc, comp
            )
        }
        None => "engine=rust-smb2 0.43.4".to_string(),
    }
}

impl NxSmbClient {
    fn build_config(&self) -> ClientConfig {
        ClientConfig {
            addr: self.addr.clone(),
            timeout: Duration::from_secs(10),
            username: self.username.clone(),
            password: self.password.clone(),
            domain: self.domain.clone(),
            auto_reconnect: true,
            compression: true,
            response_timeout: Some(Duration::from_secs(60)),
            ..Default::default()
        }
    }

    async fn ensure_client<'a>(
        &self,
        state: &'a mut SessionState,
    ) -> Result<&'a mut SmbClient, Error> {
        let need_connect = match &state.client {
            None => true,
            Some(c) => c.is_disconnected(),
        };
        if need_connect {
            state.tree = None;
            state.client = None;
            let client = SmbClient::connect(self.build_config()).await?;
            state.client = Some(client);
        }
        Ok(state.client.as_mut().expect("client just connected"))
    }

    async fn ensure_connected_share(&self, state: &mut SessionState) -> Result<(), (i32, String)> {
        let share_name = match &state.share_name {
            Some(name) => name.clone(),
            None => return Err((libc::ENOTCONN, "Not connected to a share.".to_string())),
        };
        let need_reconnect = state.tree.is_none()
            || state
                .client
                .as_ref()
                .map(|c| c.is_disconnected())
                .unwrap_or(true);
        if need_reconnect {
            state.tree = None;
            state.client = None;
            let mut client = SmbClient::connect(self.build_config())
                .await
                .map_err(|e| (error_to_errno(&e), e.to_string()))?;
            let tree = client
                .connect_share(&share_name)
                .await
                .map_err(|e| (error_to_errno(&e), e.to_string()))?;
            state.client = Some(client);
            state.tree = Some(tree);
        }
        Ok(())
    }

    async fn force_reconnect_share(&self, state: &mut SessionState) -> Result<(), (i32, String)> {
        let share_name = match &state.share_name {
            Some(name) => name.clone(),
            None => return Err((libc::ENOTCONN, "Not connected to a share.".to_string())),
        };
        state.tree = None;
        state.client = None;
        let mut client = SmbClient::connect(self.build_config())
            .await
            .map_err(|e| (error_to_errno(&e), e.to_string()))?;
        let tree = client
            .connect_share(&share_name)
            .await
            .map_err(|e| (error_to_errno(&e), e.to_string()))?;
        state.client = Some(client);
        state.tree = Some(tree);
        Ok(())
    }

    async fn connect_share(&self, share: &str) -> Result<(), (i32, String)> {
        let mut state = self.state.lock().await;
        let old_tree = state.tree.take();
        if let (Some(client), Some(old_tree)) = (state.client.as_mut(), old_tree) {
            let _ = client.disconnect_share(&old_tree).await;
        }
        let client = self
            .ensure_client(&mut state)
            .await
            .map_err(|e| (error_to_errno(&e), e.to_string()))?;
        let tree = client
            .connect_share(share)
            .await
            .map_err(|e| (error_to_errno(&e), e.to_string()))?;
        state.tree = Some(tree);
        state.share_name = Some(share.to_string());
        Ok(())
    }

    async fn disconnect_share(&self) {
        let mut state = self.state.lock().await;
        let tree = state.tree.take();
        if let (Some(client), Some(tree)) = (state.client.as_mut(), tree) {
            let _ = client.disconnect_share(&tree).await;
        }
        state.client = None;
        state.share_name = None;
    }

    async fn list_shares(&self) -> Result<String, (i32, String)> {
        let mut state = self.state.lock().await;
        let client = self
            .ensure_client(&mut state)
            .await
            .map_err(|e| (error_to_errno(&e), e.to_string()))?;
        let shares = client
            .list_shares()
            .await
            .map_err(|e| (error_to_errno(&e), e.to_string()))?;
        let mut json = String::from("[");
        for (i, info) in shares.iter().enumerate() {
            if i > 0 {
                json.push(',');
            }
            json.push_str(&json_escape(&info.name));
        }
        json.push(']');
        Ok(json)
    }

    async fn list_dir(&self, path: &str) -> Result<String, (i32, String)> {
        let rel = normalize_smb_path(path);
        let mut state = self.state.lock().await;
        self.ensure_connected_share(&mut state).await?;
        let first = {
            let SessionState { client, tree, .. } = &mut *state;
            client
                .as_mut()
                .unwrap()
                .list_directory(tree.as_mut().unwrap(), &rel)
                .await
        };
        let entries = match first {
            Ok(list) => list,
            Err(err) if is_connection_error(&err) => {
                self.force_reconnect_share(&mut state).await?;
                let SessionState { client, tree, .. } = &mut *state;
                client
                    .as_mut()
                    .unwrap()
                    .list_directory(tree.as_mut().unwrap(), &rel)
                    .await
                    .map_err(|e| (error_to_errno(&e), e.to_string()))?
            }
            Err(err) => return Err((error_to_errno(&err), err.to_string())),
        };

        let mut json = String::from("[");
        let mut first_item = true;
        for entry in entries {
            if entry.name == "." || entry.name == ".." || entry.is_link() {
                continue;
            }
            if !first_item {
                json.push(',');
            }
            first_item = false;
            let mtime = entry
                .modified
                .to_system_time()
                .and_then(|st| st.duration_since(UNIX_EPOCH).ok())
                .map(|d| format!("{:.3}", d.as_secs_f64()))
                .unwrap_or_else(|| "null".to_string());
            let size = entry.size.min(i64::MAX as u64) as i64;
            use std::fmt::Write as _;
            let _ = write!(
                json,
                "{{\"name\":{},\"is_dir\":{},\"size\":{},\"mtime\":{}}}",
                json_escape(&entry.name),
                if entry.is_directory { "true" } else { "false" },
                size,
                mtime
            );
        }
        json.push(']');
        Ok(json)
    }

    async fn file_size(&self, path: &str) -> Result<i64, (i32, String)> {
        let rel = normalize_smb_path(path);
        let mut state = self.state.lock().await;
        self.ensure_connected_share(&mut state).await?;
        let first = {
            let SessionState { client, tree, .. } = &mut *state;
            client
                .as_mut()
                .unwrap()
                .stat(tree.as_mut().unwrap(), &rel)
                .await
        };
        let info = match first {
            Ok(info) => info,
            Err(err) if is_connection_error(&err) => {
                self.force_reconnect_share(&mut state).await?;
                let SessionState { client, tree, .. } = &mut *state;
                client
                    .as_mut()
                    .unwrap()
                    .stat(tree.as_mut().unwrap(), &rel)
                    .await
                    .map_err(|e| (error_to_errno(&e), e.to_string()))?
            }
            Err(err) => return Err((error_to_errno(&err), err.to_string())),
        };
        Ok(info.size.min(i64::MAX as u64) as i64)
    }

    async fn create_dir(&self, path: &str) -> Result<(), (i32, String)> {
        let rel = normalize_smb_path(path);
        let mut state = self.state.lock().await;
        self.ensure_connected_share(&mut state).await?;
        let res = {
            let SessionState { client, tree, .. } = &mut *state;
            client
                .as_mut()
                .unwrap()
                .create_directory(tree.as_ref().unwrap(), &rel)
                .await
        };
        match res {
            Ok(()) => Ok(()),
            Err(err) if is_connection_error(&err) => {
                self.force_reconnect_share(&mut state).await?;
                let SessionState { client, tree, .. } = &mut *state;
                client
                    .as_mut()
                    .unwrap()
                    .create_directory(tree.as_ref().unwrap(), &rel)
                    .await
                    .map_err(|e| (error_to_errno(&e), e.to_string()))
            }
            Err(err) => Err((error_to_errno(&err), err.to_string())),
        }
    }

    async fn move_item(&self, source: &str, destination: &str) -> Result<(), (i32, String)> {
        let from = normalize_smb_path(source);
        let to = normalize_smb_path(destination);
        let mut state = self.state.lock().await;
        self.ensure_connected_share(&mut state).await?;
        let res = {
            let SessionState { client, tree, .. } = &mut *state;
            client
                .as_mut()
                .unwrap()
                .rename(tree.as_ref().unwrap(), &from, &to)
                .await
        };
        match res {
            Ok(()) => Ok(()),
            Err(err) if is_connection_error(&err) => {
                self.force_reconnect_share(&mut state).await?;
                let SessionState { client, tree, .. } = &mut *state;
                client
                    .as_mut()
                    .unwrap()
                    .rename(tree.as_ref().unwrap(), &from, &to)
                    .await
                    .map_err(|e| (error_to_errno(&e), e.to_string()))
            }
            Err(err) => Err((error_to_errno(&err), err.to_string())),
        }
    }

    async fn remove_item(&self, path: &str) -> Result<(), (i32, String)> {
        let rel = normalize_smb_path(path);
        if rel.is_empty() {
            return Err((libc::EINVAL, "Cannot remove share root.".to_string()));
        }
        let mut state = self.state.lock().await;
        self.ensure_connected_share(&mut state).await?;
        let attempt = {
            let SessionState { client, tree, .. } = &mut *state;
            remove_recursive_inner(client.as_mut().unwrap(), tree.as_mut().unwrap(), &rel, 0).await
        };
        match attempt {
            Ok(()) => Ok(()),
            Err(err) if is_connection_error(&err) => {
                self.force_reconnect_share(&mut state).await?;
                let SessionState { client, tree, .. } = &mut *state;
                remove_recursive_inner(client.as_mut().unwrap(), tree.as_mut().unwrap(), &rel, 0)
                    .await
                    .map_err(|e| (error_to_errno(&e), e.to_string()))
            }
            Err(err) => Err((error_to_errno(&err), err.to_string())),
        }
    }

    async fn download_file(
        &self,
        remote_path: &str,
        local_path: &str,
        max_read_size: i32,
        cb: CallbackCtx,
    ) -> Result<(), (i32, String)> {
        let rel = normalize_smb_path(remote_path);
        let (mut download, session_line) = {
            let mut state = self.state.lock().await;
            self.ensure_connected_share(&mut state).await?;
            let open_res = {
                let SessionState { client, tree, .. } = &mut *state;
                client
                    .as_mut()
                    .unwrap()
                    .open_file_download(tree.as_ref().unwrap(), &rel)
                    .await
            };
            let dl = match open_res {
                Ok(dl) => dl,
                Err(err) if is_connection_error(&err) => {
                    self.force_reconnect_share(&mut state).await?;
                    let SessionState { client, tree, .. } = &mut *state;
                    client
                        .as_mut()
                        .unwrap()
                        .open_file_download(tree.as_ref().unwrap(), &rel)
                        .await
                        .map_err(|e| (error_to_errno(&e), e.to_string()))?
                }
                Err(err) => return Err((error_to_errno(&err), err.to_string())),
            };
            let params = state.client.as_ref().and_then(|c| c.params());
            let share_enc = state.tree.as_ref().map(|t| t.encrypt_data).unwrap_or(false);
            (dl, format_session_summary(params.as_ref(), share_enc))
        };
        // Mutex is released here so other pane operations can proceed concurrently.

        let negotiated_chunk = download.chunk_size();
        if max_read_size > 0 {
            let capped = (max_read_size as u32).min(negotiated_chunk).max(1);
            // Cap chunk size for controlled read-size comparison while keeping adaptive read-ahead.
            download = download
                .with_chunk_size(capped)
                .with_read_ahead(ReadAhead::Adaptive);
        }

        let effective_chunk = download.chunk_size();
        let total_size = download.size().min(i64::MAX as u64) as i64;
        let local = Path::new(local_path);
        let mut file = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .open(local)
            .map_err(|e| (e.raw_os_error().unwrap_or(libc::EIO), e.to_string()))?;

        let started = Instant::now();
        let mut received: u64 = 0;
        let mut calls: u64 = 0;
        let mut largest_returned: usize = 0;
        let mut smb_dur = Duration::ZERO;
        let mut disk_dur = Duration::ZERO;

        let transfer_result: Result<(), (i32, String)> = async {
            loop {
                let t0 = Instant::now();
                let next = download.next_chunk().await;
                smb_dur += t0.elapsed();

                let Some(chunk_res) = next else {
                    break;
                };
                let chunk = chunk_res.map_err(|e| (error_to_errno(&e), e.to_string()))?;
                if chunk.is_empty() {
                    continue;
                }
                calls += 1;
                if chunk.len() > largest_returned {
                    largest_returned = chunk.len();
                }

                let t1 = Instant::now();
                file.write_all(&chunk)
                    .map_err(|e| (e.raw_os_error().unwrap_or(libc::EIO), e.to_string()))?;
                disk_dur += t1.elapsed();

                received += chunk.len() as u64;
                if !cb.report_progress(received.min(i64::MAX as u64) as i64, total_size) {
                    return Err((libc::ECANCELED, "Transfer cancelled.".to_string()));
                }
            }
            let flush_t0 = Instant::now();
            file.flush()
                .map_err(|e| (e.raw_os_error().unwrap_or(libc::EIO), e.to_string()))?;
            let flush_dur = flush_t0.elapsed();
            let elapsed = started.elapsed().as_secs_f64().max(0.0001);
            let peak_bytes = download.peak_in_flight_bytes();

            cb.emit_trace(&format!(
                "{session_line}\nread: {calls} chunks, chunk={effective_chunk}, largest completed={largest_returned}, returned={received}, peak_in_flight={peak_bytes}, smb={:.3}s, local={:.3}s, flush={:.3}s, total={:.3}s",
                smb_dur.as_secs_f64(),
                disk_dur.as_secs_f64(),
                flush_dur.as_secs_f64(),
                elapsed
            ));
            Ok(())
        }
        .await;

        if transfer_result.is_err() {
            drop(file);
            let _ = std::fs::remove_file(local);
        }
        transfer_result
    }

    async fn upload_file(
        &self,
        local_path: &str,
        remote_path: &str,
        cb: CallbackCtx,
    ) -> Result<(), (i32, String)> {
        let rel = normalize_smb_path(remote_path);
        let mut file = File::open(local_path)
            .map_err(|e| (e.raw_os_error().unwrap_or(libc::EIO), e.to_string()))?;
        let total_size = file
            .metadata()
            .map(|m| m.len().min(i64::MAX as u64) as i64)
            .unwrap_or(0);

        let (mut writer, session_line) = {
            let mut state = self.state.lock().await;
            self.ensure_connected_share(&mut state).await?;
            let open_res = {
                let SessionState { client, tree, .. } = &mut *state;
                client
                    .as_mut()
                    .unwrap()
                    .create_file_writer(tree.as_ref().unwrap(), &rel)
                    .await
            };
            let w = match open_res {
                Ok(w) => w,
                Err(err) if is_connection_error(&err) => {
                    self.force_reconnect_share(&mut state).await?;
                    let SessionState { client, tree, .. } = &mut *state;
                    client
                        .as_mut()
                        .unwrap()
                        .create_file_writer(tree.as_ref().unwrap(), &rel)
                        .await
                        .map_err(|e| (error_to_errno(&e), e.to_string()))?
                }
                Err(err) => return Err((error_to_errno(&err), err.to_string())),
            };
            let params = state.client.as_ref().and_then(|c| c.params());
            let share_enc = state.tree.as_ref().map(|t| t.encrypt_data).unwrap_or(false);
            (w, format_session_summary(params.as_ref(), share_enc))
        };

        let chunk_size = (writer.chunk_size() as usize).clamp(64 * 1024, 4 * 1024 * 1024);
        let mut buf = vec![0u8; chunk_size];
        let started = Instant::now();
        let mut sent: u64 = 0;
        let mut calls: u64 = 0;
        let mut disk_dur = Duration::ZERO;
        let mut smb_dur = Duration::ZERO;

        loop {
            let t0 = Instant::now();
            let n = match file.read(&mut buf) {
                Ok(n) => n,
                Err(e) => {
                    let _ = writer.abort().await;
                    return Err((e.raw_os_error().unwrap_or(libc::EIO), e.to_string()));
                }
            };
            disk_dur += t0.elapsed();
            if n == 0 {
                break;
            }
            calls += 1;
            let t1 = Instant::now();
            if let Err(err) = writer.write_chunk(&buf[..n]).await {
                let _ = writer.abort().await;
                return Err((error_to_errno(&err), err.to_string()));
            }
            smb_dur += t1.elapsed();
            sent += n as u64;
            if !cb.report_progress(sent.min(i64::MAX as u64) as i64, total_size) {
                let _ = writer.abort().await;
                return Err((libc::ECANCELED, "Transfer cancelled.".to_string()));
            }
        }

        let peak_bytes = writer.peak_in_flight_bytes();
        let effective_chunk = writer.chunk_size();
        let flush_t0 = Instant::now();
        writer
            .finish()
            .await
            .map_err(|e| (error_to_errno(&e), e.to_string()))?;
        let flush_dur = flush_t0.elapsed();
        let elapsed = started.elapsed().as_secs_f64().max(0.0001);

        cb.emit_trace(&format!(
            "{session_line}\nwrite: {calls} chunks, chunk={effective_chunk}, sent={sent}, peak_in_flight={peak_bytes}, local={:.3}s, smb={:.3}s, finish={:.3}s, total={:.3}s",
            disk_dur.as_secs_f64(),
            smb_dur.as_secs_f64(),
            flush_dur.as_secs_f64(),
            elapsed
        ));
        Ok(())
    }
}

fn remove_recursive_inner<'a>(
    client: &'a mut SmbClient,
    tree: &'a mut Tree,
    rel_path: &'a str,
    depth: usize,
) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<(), Error>> + Send + 'a>> {
    Box::pin(async move {
        if depth > 64 {
            return Err(Error::InvalidData {
                message: "Directory nesting too deep to delete.".to_string(),
            });
        }
        match client.delete_file(tree, rel_path).await {
            Ok(()) => return Ok(()),
            Err(err) if err.kind() == ErrorKind::IsADirectory => {}
            Err(err) if err.kind() == ErrorKind::AccessDenied => {
                // Windows may return ACCESS_DENIED when deleting a directory via delete_file.
                let info = client.stat(tree, rel_path).await?;
                if !info.is_directory {
                    return Err(err);
                }
            }
            Err(err) => return Err(err),
        }

        let entries = client.list_directory(tree, rel_path).await?;
        for entry in entries {
            if entry.name == "." || entry.name == ".." {
                continue;
            }
            let child_path = format!("{rel_path}/{}", entry.name);
            if entry.is_link() {
                client.delete_link(tree, &child_path).await?;
            } else if entry.is_directory {
                remove_recursive_inner(client, tree, &child_path, depth + 1).await?;
            } else {
                client.delete_file(tree, &child_path).await?;
            }
        }
        client.delete_directory(tree, rel_path).await
    })
}

fn run_ffi<F>(err_buf: *mut c_char, err_len: usize, f: F) -> i32
where
    F: FnOnce() -> Result<(), (i32, String)>,
{
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(())) => 0,
        Ok(Err((code, msg))) => {
            write_error(err_buf, err_len, &msg);
            if code == 0 {
                libc::EIO
            } else {
                code
            }
        }
        Err(_) => {
            write_error(err_buf, err_len, "Internal Rust SMB engine error.");
            libc::EIO
        }
    }
}

#[no_mangle]
pub extern "C" fn nx_smb_version() -> *const c_char {
    ENGINE_VERSION.as_ptr() as *const c_char
}

#[no_mangle]
pub extern "C" fn nx_smb_client_new(
    host: *const c_char,
    user: *const c_char,
    password: *const c_char,
    err_buf: *mut c_char,
    err_len: usize,
) -> *mut NxSmbClient {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let host_str = unsafe { read_cstr(host) }.unwrap_or("").trim();
        let user_str = unsafe { read_cstr(user) }.unwrap_or("").trim();
        let pass_str = unsafe { read_cstr(password) }.unwrap_or("");
        if host_str.is_empty() || host_str.contains('/') || user_str.is_empty() {
            write_error(
                err_buf,
                err_len,
                "Enter a computer name or IP address, share name and username.",
            );
            return std::ptr::null_mut();
        }
        let addr = format_smb_addr(host_str);
        let (domain, username) = split_domain_user(user_str);
        let client = NxSmbClient {
            addr,
            username,
            domain,
            password: pass_str.to_string(),
            state: Mutex::new(SessionState {
                client: None,
                tree: None,
                share_name: None,
            }),
        };
        Box::into_raw(Box::new(client))
    }));
    result.unwrap_or_else(|_| {
        write_error(err_buf, err_len, "Failed to initialize Rust SMB client.");
        std::ptr::null_mut()
    })
}

#[no_mangle]
pub extern "C" fn nx_smb_client_free(client: *mut NxSmbClient) {
    if client.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let boxed = unsafe { Box::from_raw(client) };
        runtime().block_on(boxed.disconnect_share());
        drop(boxed);
    }));
}

#[no_mangle]
pub extern "C" fn nx_smb_free_string(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| unsafe {
        drop(CString::from_raw(ptr));
    }));
}

#[no_mangle]
pub extern "C" fn nx_smb_connect_share(
    client: *mut NxSmbClient,
    share: *const c_char,
    err_buf: *mut c_char,
    err_len: usize,
) -> i32 {
    run_ffi(err_buf, err_len, || {
        if client.is_null() {
            return Err((libc::EINVAL, "Invalid SMB client handle.".to_string()));
        }
        let share_str = unsafe { read_cstr(share) }
            .filter(|s| !s.is_empty())
            .ok_or_else(|| (libc::EINVAL, "Missing share name.".to_string()))?;
        let handle = unsafe { &*client };
        runtime().block_on(handle.connect_share(share_str))
    })
}

#[no_mangle]
pub extern "C" fn nx_smb_disconnect_share(client: *mut NxSmbClient) -> i32 {
    if client.is_null() {
        return 0;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        let handle = unsafe { &*client };
        runtime().block_on(handle.disconnect_share());
    }));
    0
}

#[no_mangle]
pub extern "C" fn nx_smb_list_shares(
    client: *mut NxSmbClient,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_len: usize,
) -> i32 {
    run_ffi(err_buf, err_len, || {
        if client.is_null() || out_json.is_null() {
            return Err((
                libc::EINVAL,
                "Invalid arguments to list_shares.".to_string(),
            ));
        }
        unsafe { *out_json = std::ptr::null_mut() };
        let handle = unsafe { &*client };
        let json = runtime().block_on(handle.list_shares())?;
        let cstr =
            CString::new(json).map_err(|_| (libc::EIO, "Invalid UTF-8 share name.".to_string()))?;
        unsafe { *out_json = cstr.into_raw() };
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn nx_smb_list_dir(
    client: *mut NxSmbClient,
    path: *const c_char,
    out_json: *mut *mut c_char,
    err_buf: *mut c_char,
    err_len: usize,
) -> i32 {
    run_ffi(err_buf, err_len, || {
        if client.is_null() || out_json.is_null() {
            return Err((libc::EINVAL, "Invalid arguments to list_dir.".to_string()));
        }
        unsafe { *out_json = std::ptr::null_mut() };
        let path_str = unsafe { read_cstr(path) }.unwrap_or("");
        let handle = unsafe { &*client };
        let json = runtime().block_on(handle.list_dir(path_str))?;
        let cstr = CString::new(json)
            .map_err(|_| (libc::EIO, "Invalid directory listing encoding.".to_string()))?;
        unsafe { *out_json = cstr.into_raw() };
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn nx_smb_file_size(
    client: *mut NxSmbClient,
    path: *const c_char,
    out_size: *mut i64,
    err_buf: *mut c_char,
    err_len: usize,
) -> i32 {
    run_ffi(err_buf, err_len, || {
        if client.is_null() || out_size.is_null() {
            return Err((libc::EINVAL, "Invalid arguments to file_size.".to_string()));
        }
        let path_str = unsafe { read_cstr(path) }
            .ok_or_else(|| (libc::EINVAL, "Missing path.".to_string()))?;
        let handle = unsafe { &*client };
        let size = runtime().block_on(handle.file_size(path_str))?;
        unsafe { *out_size = size };
        Ok(())
    })
}

#[no_mangle]
pub extern "C" fn nx_smb_create_dir(
    client: *mut NxSmbClient,
    path: *const c_char,
    err_buf: *mut c_char,
    err_len: usize,
) -> i32 {
    run_ffi(err_buf, err_len, || {
        if client.is_null() {
            return Err((libc::EINVAL, "Invalid SMB client handle.".to_string()));
        }
        let path_str = unsafe { read_cstr(path) }
            .ok_or_else(|| (libc::EINVAL, "Missing directory path.".to_string()))?;
        let handle = unsafe { &*client };
        runtime().block_on(handle.create_dir(path_str))
    })
}

#[no_mangle]
pub extern "C" fn nx_smb_move_item(
    client: *mut NxSmbClient,
    source: *const c_char,
    destination: *const c_char,
    err_buf: *mut c_char,
    err_len: usize,
) -> i32 {
    run_ffi(err_buf, err_len, || {
        if client.is_null() {
            return Err((libc::EINVAL, "Invalid SMB client handle.".to_string()));
        }
        let src = unsafe { read_cstr(source) }
            .ok_or_else(|| (libc::EINVAL, "Missing source path.".to_string()))?;
        let dst = unsafe { read_cstr(destination) }
            .ok_or_else(|| (libc::EINVAL, "Missing destination path.".to_string()))?;
        let handle = unsafe { &*client };
        runtime().block_on(handle.move_item(src, dst))
    })
}

#[no_mangle]
pub extern "C" fn nx_smb_remove_item(
    client: *mut NxSmbClient,
    path: *const c_char,
    err_buf: *mut c_char,
    err_len: usize,
) -> i32 {
    run_ffi(err_buf, err_len, || {
        if client.is_null() {
            return Err((libc::EINVAL, "Invalid SMB client handle.".to_string()));
        }
        let path_str = unsafe { read_cstr(path) }
            .ok_or_else(|| (libc::EINVAL, "Missing path.".to_string()))?;
        let handle = unsafe { &*client };
        runtime().block_on(handle.remove_item(path_str))
    })
}

#[no_mangle]
pub extern "C" fn nx_smb_download_file(
    client: *mut NxSmbClient,
    remote_path: *const c_char,
    local_path: *const c_char,
    max_read_size: i32,
    trace_cb: NxSmbTraceCb,
    progress_cb: NxSmbProgressCb,
    user_ctx: *mut c_void,
    err_buf: *mut c_char,
    err_len: usize,
) -> i32 {
    run_ffi(err_buf, err_len, || {
        if client.is_null() {
            return Err((libc::EINVAL, "Invalid SMB client handle.".to_string()));
        }
        let remote = unsafe { read_cstr(remote_path) }
            .ok_or_else(|| (libc::EINVAL, "Missing remote path.".to_string()))?;
        let local = unsafe { read_cstr(local_path) }
            .ok_or_else(|| (libc::EINVAL, "Missing local path.".to_string()))?;
        let handle = unsafe { &*client };
        let cb = CallbackCtx {
            trace_cb,
            progress_cb,
            user_ctx,
        };
        runtime().block_on(handle.download_file(remote, local, max_read_size, cb))
    })
}

#[no_mangle]
pub extern "C" fn nx_smb_upload_file(
    client: *mut NxSmbClient,
    local_path: *const c_char,
    remote_path: *const c_char,
    trace_cb: NxSmbTraceCb,
    progress_cb: NxSmbProgressCb,
    user_ctx: *mut c_void,
    err_buf: *mut c_char,
    err_len: usize,
) -> i32 {
    run_ffi(err_buf, err_len, || {
        if client.is_null() {
            return Err((libc::EINVAL, "Invalid SMB client handle.".to_string()));
        }
        let local = unsafe { read_cstr(local_path) }
            .ok_or_else(|| (libc::EINVAL, "Missing local path.".to_string()))?;
        let remote = unsafe { read_cstr(remote_path) }
            .ok_or_else(|| (libc::EINVAL, "Missing remote path.".to_string()))?;
        let handle = unsafe { &*client };
        let cb = CallbackCtx {
            trace_cb,
            progress_cb,
            user_ctx,
        };
        runtime().block_on(handle.upload_file(local, remote, cb))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn addr_formatting_covers_ipv4_hostname_port_and_ipv6() {
        assert_eq!(format_smb_addr("192.168.1.50"), "192.168.1.50:445");
        assert_eq!(format_smb_addr("MSI"), "MSI:445");
        assert_eq!(format_smb_addr("192.168.1.50:4445"), "192.168.1.50:4445");
        assert_eq!(format_smb_addr("fe80::1"), "[fe80::1]:445");
        assert_eq!(format_smb_addr("[::1]"), "[::1]:445");
        assert_eq!(format_smb_addr("[::1]:1445"), "[::1]:1445");
    }

    #[test]
    fn domain_user_splitting() {
        assert_eq!(
            split_domain_user("WORKGROUP\\alice"),
            ("WORKGROUP".to_string(), "alice".to_string())
        );
        assert_eq!(
            split_domain_user("alice@example.com"),
            (String::new(), "alice@example.com".to_string())
        );
        assert_eq!(
            split_domain_user("  alice  "),
            (String::new(), "alice".to_string())
        );
    }

    #[test]
    fn path_normalization_strips_leading_and_repeated_slashes() {
        assert_eq!(normalize_smb_path("/"), "");
        assert_eq!(normalize_smb_path(""), "");
        assert_eq!(normalize_smb_path("/Docs/Notes.txt"), "Docs/Notes.txt");
        assert_eq!(normalize_smb_path("///a//b/c/"), "a/b/c");
    }

    #[test]
    fn json_escaping_handles_quotes_slashes_control_chars_and_unicode() {
        assert_eq!(json_escape("plain.txt"), "\"plain.txt\"");
        assert_eq!(
            json_escape("a\"b\\c\n\t\x01"),
            "\"a\\\"b\\\\c\\n\\t\\u0001\""
        );
        assert_eq!(json_escape("café™ — test.gcode"), "\"café™ — test.gcode\"");
    }

    #[test]
    fn error_kind_mapping_to_posix() {
        assert_eq!(error_kind_to_errno(ErrorKind::NotFound), libc::ENOENT);
        assert_eq!(error_kind_to_errno(ErrorKind::AlreadyExists), libc::EEXIST);
        assert_eq!(error_kind_to_errno(ErrorKind::AccessDenied), libc::EACCES);
        assert_eq!(error_kind_to_errno(ErrorKind::IsADirectory), libc::EISDIR);
        assert_eq!(
            error_kind_to_errno(ErrorKind::ConnectionLost),
            libc::ENOTCONN
        );
        assert_eq!(error_kind_to_errno(ErrorKind::TimedOut), libc::ETIMEDOUT);
        assert_eq!(error_kind_to_errno(ErrorKind::Cancelled), libc::ECANCELED);
    }

    #[test]
    fn ffi_lifecycle_rejects_empty_host_and_frees_cleanly() {
        let ver = unsafe { CStr::from_ptr(nx_smb_version()).to_str().unwrap() };
        assert!(ver.contains("0.43.4"), "version was {ver}");

        let mut err = [0 as c_char; 128];
        let empty = CString::new("").unwrap();
        let user = CString::new("alice").unwrap();
        let pass = CString::new("secret").unwrap();
        let bad = nx_smb_client_new(
            empty.as_ptr(),
            user.as_ptr(),
            pass.as_ptr(),
            err.as_mut_ptr(),
            err.len(),
        );
        assert!(bad.is_null());
        let err_msg = unsafe { CStr::from_ptr(err.as_ptr()).to_str().unwrap() };
        assert!(!err_msg.is_empty());

        let host = CString::new("127.0.0.1").unwrap();
        let good = nx_smb_client_new(
            host.as_ptr(),
            user.as_ptr(),
            pass.as_ptr(),
            err.as_mut_ptr(),
            err.len(),
        );
        assert!(!good.is_null());
        nx_smb_client_free(good);
        nx_smb_client_free(std::ptr::null_mut());
        nx_smb_free_string(std::ptr::null_mut());
    }
}
