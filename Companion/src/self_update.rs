//! Companion self-update pushed by NewExplorer on iPhone (`POST /_nx/v1/companion/update`).
//!
//! The iPhone app carries the Windows Companion built in the same CI run. It may only push it over
//! the USB cable: those requests reach the Fast Companion server from loopback through the reverse
//! USB tunnel, while Wi-Fi requests arrive from the network and are refused. Before anything is
//! replaced the upload must be newer than this Companion, match its SHA-256, be a 64-bit Windows
//! executable and carry the `NewExplorerCompanion/<version>` marker of the version it claims.
//! The running `.exe` is renamed to `.exe.old` (Windows allows renaming a running program), the new
//! file takes its name, the new Companion starts and the old one quits. The new one waits for the old
//! process to end before it opens its ports, and deletes `.exe.old` once it is listening.

use std::ffi::OsString;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::thread;
use std::time::Duration;

use crate::crypto::generate_hex_id;

/// Largest upload accepted as a Companion executable.
pub const MAX_UPDATE_BYTES: u64 = 64 * 1024 * 1024;
/// Every Companion binary embeds `NewExplorerCompanion/<version>` (its usbmuxd client name).
pub const MARKER_PREFIX: &str = "NewExplorerCompanion/";

#[derive(Debug, Clone)]
pub struct SelfUpdateTarget {
    /// The executable file the update replaces.
    pub exe_path: PathBuf,
    /// Start the new Companion and quit this one after a successful install.
    pub relaunch: bool,
}

impl SelfUpdateTarget {
    /// The running Companion on Windows. Other platforms don't take updates from the phone.
    pub fn production() -> Option<Self> {
        #[cfg(windows)]
        {
            std::env::current_exe().ok().map(|exe_path| Self {
                exe_path,
                relaunch: true,
            })
        }
        #[cfg(not(windows))]
        {
            None
        }
    }

    pub fn old_path(&self) -> PathBuf {
        with_suffix(&self.exe_path, ".old")
    }

    pub fn staging_path(&self) -> io::Result<PathBuf> {
        let id = generate_hex_id()?;
        Ok(with_suffix(&self.exe_path, &format!(".update-{id}.tmp")))
    }
}

fn with_suffix(path: &Path, suffix: &str) -> PathBuf {
    let mut raw: OsString = path.as_os_str().to_os_string();
    raw.push(suffix);
    PathBuf::from(raw)
}

/// An update refused with an HTTP status and a message for the person updating.
#[derive(Debug)]
pub enum UpdateError {
    Rejected(u16, String),
}

/// `major.minor.patch` with numeric parts only.
pub fn parse_version(raw: &str) -> Option<[u64; 3]> {
    let mut parts = raw.trim().split('.');
    let mut out = [0u64; 3];
    for slot in out.iter_mut() {
        let part = parts.next()?;
        if part.is_empty() || !part.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        *slot = part.parse().ok()?;
    }
    if parts.next().is_some() {
        return None;
    }
    Some(out)
}

/// True when `candidate` is a strictly newer version than `current`.
pub fn is_newer(candidate: &str, current: &str) -> bool {
    match (parse_version(candidate), parse_version(current)) {
        (Some(a), Some(b)) => a > b,
        _ => false,
    }
}

/// A 64-bit (x86-64) Windows PE executable.
pub fn is_windows_x64_exe(bytes: &[u8]) -> bool {
    if bytes.len() < 0x40 || &bytes[..2] != b"MZ" {
        return false;
    }
    let offset = u32::from_le_bytes([bytes[0x3C], bytes[0x3D], bytes[0x3E], bytes[0x3F]]) as usize;
    let Some(end) = offset.checked_add(6) else {
        return false;
    };
    if end > bytes.len() {
        return false;
    }
    &bytes[offset..offset + 4] == b"PE\0\0"
        && u16::from_le_bytes([bytes[offset + 4], bytes[offset + 5]]) == 0x8664
}

/// The binary names itself `NewExplorerCompanion/<version>` and that exact version (1.0.4 doesn't
/// match 1.0.41).
pub fn contains_marker(bytes: &[u8], version: &str) -> bool {
    let needle = format!("{MARKER_PREFIX}{version}");
    let needle = needle.as_bytes();
    if needle.len() > bytes.len() {
        return false;
    }
    let mut start = 0usize;
    while let Some(pos) = find(&bytes[start..], needle) {
        let at = start + pos;
        let next = bytes.get(at + needle.len()).copied();
        if !matches!(next, Some(b'0'..=b'9') | Some(b'.')) {
            return true;
        }
        start = at + 1;
    }
    false
}

fn find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || needle.len() > haystack.len() {
        return None;
    }
    let first = needle[0];
    let last_start = haystack.len() - needle.len();
    let mut i = 0usize;
    while i <= last_start {
        if haystack[i] == first && &haystack[i..i + needle.len()] == needle {
            return Some(i);
        }
        i += 1;
    }
    None
}

/// Checks a fully received upload before it may replace the Companion.
pub fn validate_upload(
    bytes: &[u8],
    claimed_version: &str,
    expected_sha256: &str,
    actual_sha256: &str,
) -> Result<(), UpdateError> {
    if !actual_sha256.eq_ignore_ascii_case(expected_sha256.trim()) {
        return Err(UpdateError::Rejected(
            400,
            "The update didn't arrive intact (SHA-256 mismatch). Try again.".to_string(),
        ));
    }
    if !is_windows_x64_exe(bytes) {
        return Err(UpdateError::Rejected(
            400,
            "The update isn't a 64-bit Windows program.".to_string(),
        ));
    }
    if !contains_marker(bytes, claimed_version) {
        return Err(UpdateError::Rejected(
            400,
            format!("The update isn't NewExplorer Companion {claimed_version}."),
        ));
    }
    Ok(())
}

/// Put the staged file in place of the Companion executable, keeping the old one as `.exe.old`.
/// If the swap fails halfway, the old executable gets its name back.
pub fn install(target: &SelfUpdateTarget, staged: &Path) -> io::Result<()> {
    let mut old = target.old_path();
    if old.exists() && fs::remove_file(&old).is_err() {
        // A previous .old is still in use; keep it and park this one under a unique name.
        old = with_suffix(&old, &format!("-{}", generate_hex_id()?));
    }
    let had_exe = target.exe_path.exists();
    if had_exe {
        fs::rename(&target.exe_path, &old)?;
    }
    if let Err(e) = fs::rename(staged, &target.exe_path) {
        if had_exe {
            let _ = fs::rename(&old, &target.exe_path);
        }
        return Err(e);
    }
    Ok(())
}

/// Remove what an earlier update left: the previous executable and interrupted uploads.
pub fn cleanup_after_update(target: &SelfUpdateTarget) {
    let Some(dir) = target.exe_path.parent() else {
        return;
    };
    let Some(name) = target.exe_path.file_name().map(|n| n.to_string_lossy().into_owned()) else {
        return;
    };
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let file = entry.file_name().to_string_lossy().into_owned();
        let leftover = file == format!("{name}.old")
            || file.starts_with(&format!("{name}.old-"))
            || (file.starts_with(&format!("{name}.update-")) && file.ends_with(".tmp"));
        if leftover {
            let _ = fs::remove_file(entry.path());
        }
    }
}

/// Wait until the Companion this one replaced has quit (it still holds the ports).
pub fn wait_for_process_exit(pid: u32, timeout: Duration) {
    #[cfg(windows)]
    {
        #[link(name = "kernel32")]
        extern "system" {
            fn OpenProcess(access: u32, inherit: i32, pid: u32) -> isize;
            fn WaitForSingleObject(handle: isize, millis: u32) -> u32;
            fn CloseHandle(handle: isize) -> i32;
        }
        const SYNCHRONIZE: u32 = 0x0010_0000;
        unsafe {
            let handle = OpenProcess(SYNCHRONIZE, 0, pid);
            if handle != 0 {
                WaitForSingleObject(handle, timeout.as_millis().min(u32::MAX as u128) as u32);
                CloseHandle(handle);
            }
        }
    }
    #[cfg(not(windows))]
    {
        let _ = pid;
        thread::sleep(timeout.min(Duration::from_millis(500)));
    }
}

/// Arguments for the new Companion: the same as this one, without a browser window, told which
/// process to wait for.
#[cfg_attr(not(windows), allow(dead_code))]
pub fn relaunch_arguments(current: &[String], pid: u32) -> Vec<String> {
    let mut args = Vec::with_capacity(current.len() + 3);
    let mut skip_next = false;
    for arg in current {
        if skip_next {
            skip_next = false;
            continue;
        }
        if arg == "--after-update" {
            skip_next = true;
            continue;
        }
        args.push(arg.clone());
    }
    if !args.iter().any(|a| a == "--no-browser" || a == "--background") {
        args.push("--no-browser".to_string());
    }
    args.push("--after-update".to_string());
    args.push(pid.to_string());
    args
}

/// After the response went out: start the new Companion, then quit this one.
pub fn schedule_restart(target: SelfUpdateTarget) {
    if !target.relaunch {
        return;
    }
    thread::spawn(move || {
        thread::sleep(Duration::from_millis(700));
        if spawn_new_companion(&target).is_ok() {
            crate::windows_tray::request_exit();
            thread::sleep(Duration::from_secs(4));
            std::process::exit(0);
        }
    });
}

#[cfg(windows)]
fn spawn_new_companion(target: &SelfUpdateTarget) -> io::Result<()> {
    use std::os::windows::process::CommandExt;
    use std::process::{Command, Stdio};
    const DETACHED_PROCESS: u32 = 0x0000_0008;
    const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
    let current: Vec<String> = std::env::args().skip(1).collect();
    Command::new(&target.exe_path)
        .args(relaunch_arguments(&current, std::process::id()))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP)
        .spawn()
        .map(|_| ())
}

#[cfg(not(windows))]
fn spawn_new_companion(_target: &SelfUpdateTarget) -> io::Result<()> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "Restarting after an update is only supported on Windows.",
    ))
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// A minimal 64-bit PE image carrying the Companion marker for `version`.
    pub(crate) fn fake_companion_exe(version: &str) -> Vec<u8> {
        let mut bytes = vec![0u8; 0x200];
        bytes[0] = b'M';
        bytes[1] = b'Z';
        bytes[0x3C..0x40].copy_from_slice(&0x80u32.to_le_bytes());
        bytes[0x80..0x84].copy_from_slice(b"PE\0\0");
        bytes[0x84..0x86].copy_from_slice(&0x8664u16.to_le_bytes());
        bytes.extend_from_slice(format!("<string>{MARKER_PREFIX}{version}</string>").as_bytes());
        bytes
    }

    #[test]
    fn versions_compare_numerically_and_reject_garbage() {
        assert_eq!(parse_version("1.0.41"), Some([1, 0, 41]));
        assert_eq!(parse_version(" 2.10.3 "), Some([2, 10, 3]));
        assert_eq!(parse_version("1.0"), None);
        assert_eq!(parse_version("1.0.41.2"), None);
        assert_eq!(parse_version("1.0.x"), None);
        assert_eq!(parse_version("1.-1.0"), None);
        assert!(is_newer("1.0.41", "1.0.40"));
        assert!(is_newer("1.1.0", "1.0.99"));
        assert!(is_newer("1.0.100", "1.0.99"));
        assert!(!is_newer("1.0.40", "1.0.40"));
        assert!(!is_newer("1.0.39", "1.0.40"));
        assert!(!is_newer("garbage", "1.0.40"));
    }

    #[test]
    fn executable_checks_require_pe_x64_and_exact_marker() {
        let exe = fake_companion_exe("1.0.41");
        assert!(is_windows_x64_exe(&exe));
        assert!(contains_marker(&exe, "1.0.41"));
        assert!(!contains_marker(&exe, "1.0.4"));
        assert!(!contains_marker(&exe, "1.0.42"));

        let mut arm = exe.clone();
        arm[0x84..0x86].copy_from_slice(&0xAA64u16.to_le_bytes());
        assert!(!is_windows_x64_exe(&arm));
        assert!(!is_windows_x64_exe(b"MZ"));
        assert!(!is_windows_x64_exe(&[0u8; 512]));
        let mut bad_offset = exe.clone();
        bad_offset[0x3C..0x40].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(!is_windows_x64_exe(&bad_offset));

        assert!(validate_upload(&exe, "1.0.41", "ABC", "abc").is_ok());
        assert!(matches!(validate_upload(&exe, "1.0.41", "abd", "abc"), Err(UpdateError::Rejected(400, _))));
        assert!(matches!(validate_upload(&exe, "1.0.42", "abc", "abc"), Err(UpdateError::Rejected(400, _))));
        assert!(matches!(validate_upload(b"plain text", "1.0.41", "abc", "abc"), Err(UpdateError::Rejected(400, _))));
    }

    #[test]
    fn install_swaps_files_keeps_old_and_cleanup_removes_leftovers() {
        let dir = std::env::temp_dir().join(format!("nx-update-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let target = SelfUpdateTarget {
            exe_path: dir.join("newexplorer-companion.exe"),
            relaunch: false,
        };
        fs::write(&target.exe_path, b"old build").unwrap();
        let staged = target.staging_path().unwrap();
        fs::write(&staged, b"new build").unwrap();
        install(&target, &staged).unwrap();
        assert_eq!(fs::read(&target.exe_path).unwrap(), b"new build");
        assert_eq!(fs::read(target.old_path()).unwrap(), b"old build");
        assert!(!staged.exists());

        // A failed swap gives the old executable its name back.
        let missing = dir.join("does-not-exist.tmp");
        assert!(install(&target, &missing).is_err());
        assert_eq!(fs::read(&target.exe_path).unwrap(), b"new build");

        let leftover = target.staging_path().unwrap();
        fs::write(&leftover, b"partial").unwrap();
        fs::write(dir.join("unrelated.txt"), b"keep").unwrap();
        cleanup_after_update(&target);
        assert!(!target.old_path().exists());
        assert!(!leftover.exists());
        assert!(target.exe_path.exists());
        assert!(dir.join("unrelated.txt").exists());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn relaunch_arguments_keep_settings_and_point_at_old_process() {
        let args = relaunch_arguments(&["--root".to_string(), "D:\\Shared".to_string()], 42);
        assert_eq!(args, vec!["--root", "D:\\Shared", "--no-browser", "--after-update", "42"]);
        let again = relaunch_arguments(
            &["--background".to_string(), "--after-update".to_string(), "7".to_string()],
            99,
        );
        assert_eq!(again, vec!["--background", "--after-update", "99"]);
    }
}
