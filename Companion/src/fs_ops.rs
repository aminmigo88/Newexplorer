//! Root-jailed filesystem operations, atomic staging, parallel chunked upload manager,
//! recursive measurement, and server-side search.

use std::collections::{HashMap, VecDeque};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::{Mutex, RwLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::crypto::{generate_hex_id, Sha256};

pub const DEFAULT_UPLOAD_CHUNK_SIZE: usize = 4 * 1024 * 1024;
pub const MAX_UPLOAD_SESSIONS: usize = 64;
const STALE_UPLOAD_TTL: Duration = Duration::from_secs(3600);

#[derive(Debug, Clone)]
pub struct FsEntry {
    pub name: String,
    pub rel_path: String,
    pub is_dir: bool,
    pub size: u64,
    pub modified: Option<SystemTime>,
}

#[derive(Debug, Clone)]
pub struct SearchHit {
    pub name: String,
    pub parent_rel: String,
    pub is_dir: bool,
    pub size: u64,
    pub modified: Option<SystemTime>,
}

#[derive(Debug, Clone, Default)]
pub struct DirMeasure {
    pub bytes: u64,
    pub files: u64,
    pub folders: u64,
}

#[derive(Debug)]
pub enum FsError {
    Forbidden(String),
    NotFound(String),
    Conflict(String),
    BadRequest(String),
    Io(io::Error),
}

impl From<io::Error> for FsError {
    fn from(e: io::Error) -> Self {
        match e.kind() {
            io::ErrorKind::NotFound => FsError::NotFound(e.to_string()),
            io::ErrorKind::AlreadyExists => FsError::Conflict(e.to_string()),
            io::ErrorKind::PermissionDenied => FsError::Forbidden(e.to_string()),
            _ => FsError::Io(e),
        }
    }
}

impl std::fmt::Display for FsError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            FsError::Forbidden(m)
            | FsError::NotFound(m)
            | FsError::Conflict(m)
            | FsError::BadRequest(m) => f.write_str(m),
            FsError::Io(e) => write!(f, "{e}"),
        }
    }
}

/// Normalizes a logical WebDAV/API path (e.g. `"/Docs//Notes/"` -> `"/Docs/Notes"`).
/// Rejects path traversal (`..`), NUL bytes, backslashes, or control characters.
pub fn normalize_logical_path(raw: &str) -> Result<String, FsError> {
    if raw.contains('\0') || raw.contains('\\') {
        return Err(FsError::Forbidden("Invalid path characters.".to_string()));
    }
    let mut segments: Vec<&str> = Vec::new();
    for seg in raw.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            return Err(FsError::Forbidden("Path traversal is not allowed.".to_string()));
        }
        if seg.chars().any(|c| (c as u32) < 0x20) {
            return Err(FsError::Forbidden("Control characters in path.".to_string()));
        }
        segments.push(seg);
    }
    if segments.is_empty() {
        Ok("/".to_string())
    } else {
        Ok(format!("/{}", segments.join("/")))
    }
}

/// Resolves a logical path strictly inside `canonical_root`, verifying that no existing
/// ancestor or target escapes the root via symlinks/junctions.
pub fn resolve_jailed_path(canonical_root: &Path, logical: &str) -> Result<(String, PathBuf), FsError> {
    let norm = normalize_logical_path(logical)?;
    let mut current = canonical_root.to_path_buf();
    if norm == "/" {
        return Ok((norm, current));
    }
    let parts: Vec<&str> = norm[1..].split('/').collect();
    for (idx, seg) in parts.iter().enumerate() {
        if seg.contains(':') && cfg!(windows) {
            return Err(FsError::Forbidden("Invalid Windows filename character.".to_string()));
        }
        let candidate = current.join(seg);
        match fs::symlink_metadata(&candidate) {
            Ok(meta) => {
                if meta.file_type().is_symlink() {
                    return Err(FsError::Forbidden(
                        "Symbolic links are not accessible over WebDAV.".to_string(),
                    ));
                }
                let canon = fs::canonicalize(&candidate)?;
                if !canon.starts_with(canonical_root) {
                    return Err(FsError::Forbidden("Path escapes shared root.".to_string()));
                }
                current = canon;
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                // Remaining segments do not exist yet (e.g. MKCOL, PUT, MOVE destination).
                // Ensure the existing parent is inside canonical_root and append remaining safe names.
                for rest in &parts[idx..] {
                    if rest.contains(':') && cfg!(windows) {
                        return Err(FsError::Forbidden("Invalid Windows filename character.".to_string()));
                    }
                    let mut comps = Path::new(rest).components();
                    match (comps.next(), comps.next()) {
                        (Some(Component::Normal(_)), None) => current.push(rest),
                        _ => return Err(FsError::Forbidden("Invalid path segment.".to_string())),
                    }
                }
                break;
            }
            Err(e) => return Err(FsError::from(e)),
        }
    }
    if !current.starts_with(canonical_root) {
        return Err(FsError::Forbidden("Resolved path escapes shared root.".to_string()));
    }
    Ok((norm, current))
}

pub fn list_directory(canonical_root: &Path, logical: &str) -> Result<Vec<FsEntry>, FsError> {
    let (norm, dir_path) = resolve_jailed_path(canonical_root, logical)?;
    let meta = fs::symlink_metadata(&dir_path)?;
    if !meta.is_dir() {
        return Err(FsError::BadRequest("Path is not a directory.".to_string()));
    }
    let mut entries = Vec::new();
    for item in fs::read_dir(&dir_path)? {
        let Ok(entry) = item else { continue };
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        if name.starts_with(".NX-") {
            continue;
        }
        let Ok(m) = entry.metadata() else { continue };
        let Ok(sym) = fs::symlink_metadata(entry.path()) else {
            continue;
        };
        if sym.file_type().is_symlink() {
            continue;
        }
        let is_dir = m.is_dir();
        let rel_path = if norm == "/" {
            format!("/{name}")
        } else {
            format!("{norm}/{name}")
        };
        entries.push(FsEntry {
            name,
            rel_path,
            is_dir,
            size: if is_dir { 0 } else { m.len() },
            modified: m.modified().ok(),
        });
    }
    entries.sort_by(|a, b| {
        b.is_dir
            .cmp(&a.is_dir)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
            .then_with(|| a.name.cmp(&b.name))
    });
    Ok(entries)
}

pub fn stat_entry(canonical_root: &Path, logical: &str) -> Result<FsEntry, FsError> {
    let (norm, path) = resolve_jailed_path(canonical_root, logical)?;
    let meta = fs::symlink_metadata(&path)?;
    if meta.file_type().is_symlink() {
        return Err(FsError::Forbidden("Symbolic links are unsupported.".to_string()));
    }
    let name = if norm == "/" {
        String::new()
    } else {
        norm.rsplit('/').next().unwrap_or("").to_string()
    };
    let is_dir = meta.is_dir();
    Ok(FsEntry {
        name,
        rel_path: norm,
        is_dir,
        size: if is_dir { 0 } else { meta.len() },
        modified: meta.modified().ok(),
    })
}

pub fn sha256_file(path: &Path) -> io::Result<(String, u64)> {
    let mut f = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 256 * 1024];
    let mut total = 0u64;
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        total += n as u64;
    }
    Ok((hasher.finalize_hex(), total))
}

pub fn measure_directory(canonical_root: &Path, logical: &str) -> Result<DirMeasure, FsError> {
    let (_norm, root_dir) = resolve_jailed_path(canonical_root, logical)?;
    let meta = fs::symlink_metadata(&root_dir)?;
    if !meta.is_dir() {
        return Err(FsError::BadRequest("Path is not a directory.".to_string()));
    }
    let mut measure = DirMeasure::default();
    let mut stack = vec![root_dir];
    let mut visited = 0usize;
    while let Some(dir) = stack.pop() {
        visited += 1;
        if visited > 50_000 {
            break;
        }
        let Ok(rd) = fs::read_dir(&dir) else {
            if visited == 1 {
                return Err(FsError::Forbidden("Cannot read directory.".to_string()));
            }
            continue;
        };
        for item in rd.flatten() {
            let path = item.path();
            let Ok(sym) = fs::symlink_metadata(&path) else {
                continue;
            };
            if sym.file_type().is_symlink() {
                continue;
            }
            if let Some(name) = path.file_name().and_then(|s| s.to_str()) {
                if name.starts_with(".NX-") {
                    continue;
                }
            }
            if sym.is_dir() {
                measure.folders += 1;
                stack.push(path);
            } else if sym.is_file() {
                measure.files += 1;
                measure.bytes = measure.bytes.saturating_add(sym.len());
            }
        }
    }
    Ok(measure)
}

pub fn search_files(
    canonical_root: &Path,
    logical: &str,
    query: &str,
    include_hidden: bool,
    limit: usize,
) -> Result<Vec<SearchHit>, FsError> {
    let (norm, start_dir) = resolve_jailed_path(canonical_root, logical)?;
    let meta = fs::symlink_metadata(&start_dir)?;
    if !meta.is_dir() {
        return Err(FsError::BadRequest("Search root is not a directory.".to_string()));
    }
    let needle = query.trim().to_lowercase();
    if needle.is_empty() {
        return Ok(Vec::new());
    }
    let cap = limit.clamp(1, 500);
    let mut results = Vec::new();
    let mut queue: VecDeque<(PathBuf, String)> = VecDeque::new();
    queue.push_back((start_dir, norm));
    let mut visited = 0usize;

    while let Some((dir, rel_dir)) = queue.pop_front() {
        visited += 1;
        if visited > 25_000 {
            break;
        }
        let Ok(rd) = fs::read_dir(&dir) else {
            continue;
        };
        for item in rd.flatten() {
            let path = item.path();
            let Ok(name) = item.file_name().into_string() else {
                continue;
            };
            if name.starts_with(".NX-") {
                continue;
            }
            if !include_hidden && name.starts_with('.') {
                continue;
            }
            let Ok(sym) = fs::symlink_metadata(&path) else {
                continue;
            };
            if sym.file_type().is_symlink() {
                continue;
            }
            let is_dir = sym.is_dir();
            if name.to_lowercase().contains(&needle) {
                results.push(SearchHit {
                    name: name.clone(),
                    parent_rel: rel_dir.clone(),
                    is_dir,
                    size: if is_dir { 0 } else { sym.len() },
                    modified: sym.modified().ok(),
                });
                if results.len() >= cap {
                    return Ok(results);
                }
            }
            if is_dir {
                let child_rel = if rel_dir == "/" {
                    format!("/{name}")
                } else {
                    format!("{rel_dir}/{name}")
                };
                queue.push_back((path, child_rel));
            }
        }
    }
    Ok(results)
}

pub fn create_dir(canonical_root: &Path, logical: &str) -> Result<(), FsError> {
    let (norm, target) = resolve_jailed_path(canonical_root, logical)?;
    if norm == "/" {
        return Err(FsError::Conflict("Root already exists.".to_string()));
    }
    let Some(parent) = target.parent() else {
        return Err(FsError::Conflict("Missing parent directory.".to_string()));
    };
    if !parent.exists() {
        return Err(FsError::Conflict("Parent directory does not exist.".to_string()));
    }
    if target.exists() {
        return Err(FsError::Conflict("Item already exists.".to_string()));
    }
    fs::create_dir(&target)?;
    Ok(())
}

/// Safely removes a file or directory recursively without traversing symlinks/junctions.
pub fn remove_item(canonical_root: &Path, logical: &str) -> Result<(), FsError> {
    let (norm, target) = resolve_jailed_path(canonical_root, logical)?;
    if norm == "/" {
        return Err(FsError::Forbidden("Cannot delete shared root.".to_string()));
    }
    remove_path_safe(&target, 0)?;
    Ok(())
}

fn remove_path_safe(path: &Path, depth: usize) -> io::Result<()> {
    if depth > 128 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Directory nesting too deep to delete.",
        ));
    }
    let meta = fs::symlink_metadata(path)?;
    if meta.file_type().is_symlink() || meta.is_file() {
        return fs::remove_file(path);
    }
    if meta.is_dir() {
        for item in fs::read_dir(path)? {
            let entry = item?;
            remove_path_safe(&entry.path(), depth + 1)?;
        }
        return fs::remove_dir(path);
    }
    fs::remove_file(path)
}

/// Moves or renames an item, respecting `overwrite` and handling Windows/macOS case-only renames
/// and rollback-safe replacements.
pub fn move_item(
    canonical_root: &Path,
    src_logical: &str,
    dst_logical: &str,
    overwrite: bool,
) -> Result<bool, FsError> {
    let (src_norm, src_path) = resolve_jailed_path(canonical_root, src_logical)?;
    let (dst_norm, dst_path) = resolve_jailed_path(canonical_root, dst_logical)?;
    if src_norm == "/" || dst_norm == "/" {
        return Err(FsError::Forbidden("Cannot move the shared root.".to_string()));
    }
    if !src_path.exists() {
        return Err(FsError::NotFound("Source item not found.".to_string()));
    }
    if src_norm == dst_norm {
        return Ok(false);
    }
    if dst_norm.starts_with(&format!("{src_norm}/")) {
        return Err(FsError::Conflict("Cannot move a folder into itself.".to_string()));
    }
    let Some(dst_parent) = dst_path.parent() else {
        return Err(FsError::Conflict("Missing destination parent.".to_string()));
    };
    if !dst_parent.exists() {
        return Err(FsError::Conflict(
            "Destination parent directory does not exist.".to_string(),
        ));
    }

    let desired_leaf = dst_norm
        .rsplit('/')
        .next()
        .ok_or_else(|| FsError::BadRequest("Invalid destination name.".to_string()))?;
    let target_with_casing = dst_parent.join(desired_leaf);

    // Case-only rename (same folder, case-insensitively equal): two-phase rename via temp name.
    // Use the exact logical leaf name because fs::canonicalize returns the old on-disk casing on
    // case-insensitive filesystems (macOS APFS / Windows NTFS).
    if src_norm.eq_ignore_ascii_case(&dst_norm) {
        let id = generate_hex_id().map_err(FsError::Io)?;
        let temp = dst_parent.join(format!(".NX-case-{id}"));
        fs::rename(&src_path, &temp)?;
        if let Err(e) = fs::rename(&temp, &target_with_casing) {
            let _ = fs::rename(&temp, &src_path);
            return Err(FsError::from(e));
        }
        return Ok(true);
    }

    let existed = dst_path.exists();
    if existed && !overwrite {
        return Err(FsError::Conflict("Destination already exists.".to_string()));
    }
    replace_atomically(&src_path, &target_with_casing)?;
    Ok(existed)
}

pub fn copy_item(
    canonical_root: &Path,
    src_logical: &str,
    dst_logical: &str,
    overwrite: bool,
) -> Result<bool, FsError> {
    let (src_norm, src_path) = resolve_jailed_path(canonical_root, src_logical)?;
    let (dst_norm, dst_path) = resolve_jailed_path(canonical_root, dst_logical)?;
    if src_norm == "/" || dst_norm == "/" {
        return Err(FsError::Forbidden("Cannot copy the shared root.".to_string()));
    }
    let meta = fs::symlink_metadata(&src_path)?;
    if !meta.is_file() {
        return Err(FsError::BadRequest("Server-side COPY only supports files.".to_string()));
    }
    let Some(dst_parent) = dst_path.parent() else {
        return Err(FsError::Conflict("Missing destination parent.".to_string()));
    };
    if !dst_parent.exists() {
        return Err(FsError::Conflict("Destination parent does not exist.".to_string()));
    }
    let existed = dst_path.exists();
    if existed && !overwrite {
        return Err(FsError::Conflict("Destination already exists.".to_string()));
    }
    let id = generate_hex_id().map_err(FsError::Io)?;
    let staged = dst_parent.join(format!(".NX-copy-{id}"));
    if let Err(e) = fs::copy(&src_path, &staged) {
        let _ = fs::remove_file(&staged);
        return Err(FsError::from(e));
    }
    if let Err(e) = replace_atomically(&staged, &dst_path) {
        let _ = fs::remove_file(&staged);
        return Err(e);
    }
    Ok(existed)
}

/// Atomically moves `staged` to `dst`, preserving any existing `dst` via a temporary backup
/// if the rename fails (critical for both crash safety and Windows rename semantics).
pub fn replace_atomically(staged: &Path, dst: &Path) -> Result<(), FsError> {
    if !dst.exists() {
        fs::rename(staged, dst)?;
        return Ok(());
    }
    let parent = dst
        .parent()
        .ok_or_else(|| FsError::BadRequest("Missing parent path.".to_string()))?;
    let id = generate_hex_id().map_err(FsError::Io)?;
    let backup = parent.join(format!(".NX-bak-{id}"));
    fs::rename(dst, &backup)?;
    match fs::rename(staged, dst) {
        Ok(()) => {
            let _ = remove_path_safe(&backup, 0);
            Ok(())
        }
        Err(e) => {
            let _ = fs::rename(&backup, dst);
            Err(FsError::from(e))
        }
    }
}

pub fn mtime_epoch(time: Option<SystemTime>) -> Option<f64> {
    time.and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs_f64())
}

/// Manages active parallel chunked uploads (`/_nx/v1/upload/*`).
pub struct UploadManager {
    sessions: Mutex<HashMap<String, std::sync::Arc<UploadSession>>>,
}

pub struct UploadSession {
    pub target_path: PathBuf,
    pub staged_path: PathBuf,
    pub expected_size: u64,
    pub overwrite: bool,
    pub last_activity: Mutex<Instant>,
    /// Single open handle for the staged file, locked only around short disk seek+write slices
    /// (never while waiting on network reads) and dropped before commit/abort rename on Windows.
    file: Mutex<Option<File>>,
    /// Shared lock held for reading during chunk writes, and exclusively during commit/abort
    /// so zero Windows file handles remain open when renaming or deleting `staged_path`.
    pub io_gate: RwLock<bool>,
}

impl UploadSession {
    fn close_file(&self) {
        if let Ok(mut guard) = self.file.lock() {
            if let Some(mut f) = guard.take() {
                let _ = f.flush();
            }
        }
    }
}

impl UploadManager {
    pub fn new() -> Self {
        Self {
            sessions: Mutex::new(HashMap::new()),
        }
    }

    pub fn init_upload(
        &self,
        canonical_root: &Path,
        logical_path: &str,
        expected_size: u64,
        overwrite: bool,
    ) -> Result<String, FsError> {
        self.cleanup_stale();
        let (norm, target_path) = resolve_jailed_path(canonical_root, logical_path)?;
        if norm == "/" {
            return Err(FsError::BadRequest("Cannot upload over root directory.".to_string()));
        }
        let parent = target_path
            .parent()
            .ok_or_else(|| FsError::Conflict("Missing parent directory.".to_string()))?;
        if !parent.exists() {
            return Err(FsError::Conflict("Parent directory does not exist.".to_string()));
        }
        if target_path.exists() && !overwrite {
            return Err(FsError::Conflict("Target file already exists.".to_string()));
        }
        if target_path.is_dir() {
            return Err(FsError::Conflict("Target path is a directory.".to_string()));
        }

        let id = generate_hex_id().map_err(FsError::Io)?;
        let staged_path = parent.join(format!(".NX-up-{id}"));
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&staged_path)?;
        if expected_size > 0 {
            if let Err(e) = file.set_len(expected_size) {
                drop(file);
                let _ = fs::remove_file(&staged_path);
                return Err(FsError::from(e));
            }
        }

        let session = std::sync::Arc::new(UploadSession {
            target_path,
            staged_path,
            expected_size,
            overwrite,
            last_activity: Mutex::new(Instant::now()),
            file: Mutex::new(Some(file)),
            io_gate: RwLock::new(true),
        });

        let mut map = self.sessions.lock().unwrap();
        if map.len() >= MAX_UPLOAD_SESSIONS {
            session.close_file();
            let _ = fs::remove_file(&session.staged_path);
            return Err(FsError::Conflict("Too many active upload sessions.".to_string()));
        }
        map.insert(id.clone(), session);
        Ok(id)
    }

    /// Streams a chunk at `offset` into the session's staged file.
    /// `reader_fn` receives a slice-writing sink that acquires the file mutex only for each
    /// short disk write so parallel streams can read from network sockets concurrently.
    pub fn write_chunk<F>(&self, id: &str, offset: u64, chunk_len: u64, reader_fn: F) -> Result<u64, FsError>
    where
        F: FnOnce(&mut dyn FnMut(&[u8]) -> io::Result<()>) -> io::Result<u64>,
    {
        let session = {
            let map = self.sessions.lock().unwrap();
            map.get(id).cloned()
        }
        .ok_or_else(|| FsError::NotFound("Upload session not found.".to_string()))?;

        let end = offset
            .checked_add(chunk_len)
            .ok_or_else(|| FsError::BadRequest("Chunk offset overflow.".to_string()))?;
        if end > session.expected_size {
            return Err(FsError::BadRequest(format!(
                "Chunk range {offset}..{end} exceeds declared size {}.",
                session.expected_size
            )));
        }

        let active = session.io_gate.read().unwrap();
        if !*active {
            return Err(FsError::Conflict("Upload session is already closed.".to_string()));
        }

        if let Ok(mut ts) = session.last_activity.lock() {
            *ts = Instant::now();
        }

        let mut cursor = offset;
        let mut write_slice = |bytes: &[u8]| -> io::Result<()> {
            if bytes.is_empty() {
                return Ok(());
            }
            let mut guard = session.file.lock().unwrap();
            let Some(file) = guard.as_mut() else {
                return Err(io::Error::new(
                    io::ErrorKind::BrokenPipe,
                    "Upload file handle is closed.",
                ));
            };
            file.seek(SeekFrom::Start(cursor))?;
            file.write_all(bytes)?;
            cursor = cursor
                .checked_add(bytes.len() as u64)
                .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "Chunk offset overflow"))?;
            Ok(())
        };

        let written = reader_fn(&mut write_slice)?;
        if let Ok(mut ts) = session.last_activity.lock() {
            *ts = Instant::now();
        }
        Ok(written)
    }

    pub fn commit_upload(
        &self,
        id: &str,
        expected_sha256: Option<&str>,
    ) -> Result<(u64, String), FsError> {
        let session = {
            let mut map = self.sessions.lock().unwrap();
            map.remove(id)
        }
        .ok_or_else(|| FsError::NotFound("Upload session not found.".to_string()))?;

        // Wait for any in-flight chunk writes to finish and close the file handle cleanly before
        // hashing and renaming (required on Windows where open handles block rename/delete).
        let mut active = session.io_gate.write().unwrap();
        *active = false;
        session.close_file();

        let (actual_sha, actual_size) = match sha256_file(&session.staged_path) {
            Ok(pair) => pair,
            Err(e) => {
                let _ = fs::remove_file(&session.staged_path);
                return Err(FsError::from(e));
            }
        };

        if actual_size != session.expected_size {
            let _ = fs::remove_file(&session.staged_path);
            return Err(FsError::BadRequest(format!(
                "Uploaded size {actual_size} does not match expected {}.",
                session.expected_size
            )));
        }

        if let Some(want) = expected_sha256 {
            let trimmed = want.trim();
            if !trimmed.is_empty() && !actual_sha.eq_ignore_ascii_case(trimmed) {
                let _ = fs::remove_file(&session.staged_path);
                return Err(FsError::BadRequest(
                    "SHA-256 checksum mismatch on upload commit.".to_string(),
                ));
            }
        }

        if session.target_path.exists() && !session.overwrite {
            let _ = fs::remove_file(&session.staged_path);
            return Err(FsError::Conflict("Target file already exists.".to_string()));
        }

        if let Err(e) = replace_atomically(&session.staged_path, &session.target_path) {
            let _ = fs::remove_file(&session.staged_path);
            return Err(e);
        }

        Ok((actual_size, actual_sha))
    }

    pub fn abort_upload(&self, id: &str) -> bool {
        let session = {
            let mut map = self.sessions.lock().unwrap();
            map.remove(id)
        };
        if let Some(session) = session {
            let mut active = session.io_gate.write().unwrap();
            *active = false;
            session.close_file();
            let _ = fs::remove_file(&session.staged_path);
            true
        } else {
            false
        }
    }

    pub fn cleanup_stale(&self) {
        let mut expired = Vec::new();
        {
            let mut map = self.sessions.lock().unwrap();
            let now = Instant::now();
            map.retain(|_, s| {
                let last = s
                    .last_activity
                    .lock()
                    .map(|t| *t)
                    .unwrap_or(now);
                if now.duration_since(last) > STALE_UPLOAD_TTL {
                    expired.push(s.clone());
                    false
                } else {
                    true
                }
            });
        }
        for s in expired {
            let mut active = s.io_gate.write().unwrap();
            *active = false;
            s.close_file();
            let _ = fs::remove_file(&s.staged_path);
        }
    }
}

impl Drop for UploadManager {
    fn drop(&mut self) {
        if let Ok(mut map) = self.sessions.lock() {
            for (_, s) in map.drain() {
                s.close_file();
                let _ = fs::remove_file(&s.staged_path);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn path_jail_blocks_traversal_and_resolves_clean_paths() {
        let tmp = std::env::temp_dir().join(format!("nx-jail-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(tmp.join("sub")).unwrap();
        let root = fs::canonicalize(&tmp).unwrap();

        assert!(resolve_jailed_path(&root, "/../etc/passwd").is_err());
        assert!(resolve_jailed_path(&root, "/sub/../../outside").is_err());
        assert!(resolve_jailed_path(&root, "/bad\\slash").is_err());
        assert!(resolve_jailed_path(&root, "/bad\0null").is_err());

        let (norm, resolved) = resolve_jailed_path(&root, "///sub//newfile.txt").unwrap();
        assert_eq!(norm, "/sub/newfile.txt");
        assert_eq!(resolved, root.join("sub").join("newfile.txt"));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn upload_manager_idempotent_retry_and_single_handle_commit_work() {
        let tmp = std::env::temp_dir().join(format!("nx-upm-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&tmp).unwrap();
        let root = fs::canonicalize(&tmp).unwrap();
        let mgr = UploadManager::new();

        let id = mgr.init_upload(&root, "/big.bin", 16384, true).unwrap();

        // Write second half, then write first half with corrupt bytes, then retry first half cleanly.
        let part2 = vec![0xBBu8; 8192];
        let bad_part1 = vec![0x11u8; 8192];
        let good_part1 = vec![0xAAu8; 8192];

        mgr.write_chunk(&id, 8192, 8192, |sink| {
            sink(&part2)?;
            Ok(part2.len() as u64)
        })
        .unwrap();
        mgr.write_chunk(&id, 0, 8192, |sink| {
            sink(&bad_part1)?;
            Ok(bad_part1.len() as u64)
        })
        .unwrap();
        // Idempotent retry overwrites offset 0 with clean bytes.
        mgr.write_chunk(&id, 0, 8192, |sink| {
            sink(&good_part1[..4096])?;
            sink(&good_part1[4096..])?;
            Ok(good_part1.len() as u64)
        })
        .unwrap();

        // 64-bit offset above declared size (>4 GiB) must be rejected without overflowing.
        assert!(mgr
            .write_chunk(&id, 5_368_709_120, 4096, |_| Ok(4096))
            .is_err());

        let mut expected = Vec::with_capacity(16384);
        expected.extend_from_slice(&good_part1);
        expected.extend_from_slice(&part2);
        let mut h = Sha256::new();
        h.update(&expected);
        let expected_sha = h.finalize_hex();

        let (sz, actual_sha) = mgr.commit_upload(&id, Some(&expected_sha)).unwrap();
        assert_eq!(sz, 16384);
        assert_eq!(actual_sha, expected_sha);
        assert_eq!(fs::read(root.join("big.bin")).unwrap(), expected);

        let _ = fs::remove_dir_all(&tmp);
    }
}
