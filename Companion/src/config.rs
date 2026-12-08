//! Zero-CLI persistent configuration, Windows startup auto-launch (`HKCU\...\Run`),
//! and local drive/folder browsing for the in-browser Windows folder picker.

use std::env;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use crate::crypto::generate_pairing_token;
use crate::protocol::{json_escape, parse_flat_json_object, JsonVal};

#[derive(Debug, Clone)]
pub struct AppConfig {
    pub shared_root: PathBuf,
    pub lan_enabled: bool,
    pub lan_port: u16,
    pub ui_port: u16,
    pub lan_token: String,
}

impl AppConfig {
    pub fn default_config_path() -> PathBuf {
        #[cfg(windows)]
        {
            if let Ok(appdata) = env::var("APPDATA") {
                if !appdata.trim().is_empty() {
                    return PathBuf::from(appdata)
                        .join("NewExplorer")
                        .join("config.json");
                }
            }
        }
        if let Ok(home) = env::var("HOME").or_else(|_| env::var("USERPROFILE")) {
            if !home.trim().is_empty() {
                return PathBuf::from(home)
                    .join(".config")
                    .join("newexplorer")
                    .join("config.json");
            }
        }
        PathBuf::from("newexplorer-companion.json")
    }

    pub fn default_shared_root() -> PathBuf {
        let base = env::var("USERPROFILE")
            .or_else(|_| env::var("HOME"))
            .ok()
            .filter(|s| !s.trim().is_empty())
            .map(PathBuf::from);
        if let Some(home) = base {
            let downloads = home.join("Downloads");
            if downloads.is_dir() {
                return downloads;
            }
            if home.is_dir() {
                return home;
            }
        }
        env::current_dir().unwrap_or_else(|_| PathBuf::from("."))
    }

    pub fn load_or_create(path: &Path) -> Self {
        if let Ok(raw) = fs::read_to_string(path) {
            if let Some(obj) = parse_flat_json_object(&raw) {
                let root = match obj.get("shared_root") {
                    Some(JsonVal::Str(s)) if Path::new(s).is_dir() => PathBuf::from(s),
                    _ => Self::default_shared_root(),
                };
                let lan_enabled = match obj.get("lan_enabled") {
                    Some(JsonVal::Bool(b)) => *b,
                    _ => true,
                };
                let lan_port = match obj.get("lan_port") {
                    Some(JsonVal::Int(n)) if (1..=65535).contains(n) => *n as u16,
                    _ => 8088,
                };
                let ui_port = match obj.get("ui_port") {
                    Some(JsonVal::Int(n)) if (1..=65535).contains(n) => *n as u16,
                    _ => 8089,
                };
                let lan_token = match obj.get("lan_token") {
                    Some(JsonVal::Str(s)) if !s.trim().is_empty() => s.clone(),
                    _ => generate_pairing_token().unwrap_or_else(|_| "NEWEXPLORER".to_string()),
                };
                return Self {
                    shared_root: root,
                    lan_enabled,
                    lan_port,
                    ui_port,
                    lan_token,
                };
            }
        }
        let cfg = Self {
            shared_root: Self::default_shared_root(),
            lan_enabled: true,
            lan_port: 8088,
            ui_port: 8089,
            lan_token: generate_pairing_token().unwrap_or_else(|_| "NEWEXPLORER".to_string()),
        };
        let _ = cfg.save(path);
        cfg
    }

    pub fn save(&self, path: &Path) -> io::Result<()> {
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        let clean_root = strip_verbatim_prefix(&self.shared_root);
        let json = format!(
            "{{\n  \"shared_root\": {},\n  \"lan_enabled\": {},\n  \"lan_port\": {},\n  \"ui_port\": {},\n  \"lan_token\": {}\n}}\n",
            json_escape(&clean_root),
            if self.lan_enabled { "true" } else { "false" },
            self.lan_port,
            self.ui_port,
            json_escape(&self.lan_token)
        );
        fs::write(path, json)
    }
}

pub fn strip_verbatim_prefix(path: &Path) -> String {
    let s = path.to_string_lossy();
    if let Some(rest) = s.strip_prefix(r"\\?\") {
        rest.to_string()
    } else {
        s.into_owned()
    }
}

#[derive(Debug, Clone)]
pub struct FolderChoice {
    pub name: String,
    pub path: String,
}

/// Enumerate top-level quick folders & drives on this PC for the in-browser folder picker.
pub fn list_pc_roots() -> Vec<FolderChoice> {
    let mut out = Vec::new();
    if let Ok(home) = env::var("USERPROFILE").or_else(|_| env::var("HOME")) {
        let hp = PathBuf::from(&home);
        if hp.is_dir() {
            for label in ["Downloads", "Desktop", "Documents", "Pictures", "Videos"] {
                let sub = hp.join(label);
                if sub.is_dir() {
                    out.push(FolderChoice {
                        name: label.to_string(),
                        path: strip_verbatim_prefix(&sub),
                    });
                }
            }
            out.push(FolderChoice {
                name: "User Home".to_string(),
                path: strip_verbatim_prefix(&hp),
            });
        }
    }
    #[cfg(windows)]
    {
        for letter in b'A'..=b'Z' {
            let root = format!("{}:\\", letter as char);
            if Path::new(&root).is_dir() {
                out.push(FolderChoice {
                    name: format!("Drive ({}:)", letter as char),
                    path: root,
                });
            }
        }
    }
    #[cfg(not(windows))]
    {
        out.push(FolderChoice {
            name: "/".to_string(),
            path: "/".to_string(),
        });
    }
    out
}

/// List immediate subdirectories of a local folder for the in-browser Windows folder picker.
pub fn list_pc_subdirs(dir: &Path) -> io::Result<(Option<String>, Vec<FolderChoice>)> {
    let canon = fs::canonicalize(dir)?;
    let parent = canon.parent().map(strip_verbatim_prefix);
    let mut folders = Vec::new();
    for entry in fs::read_dir(&canon)? {
        let Ok(entry) = entry else { continue };
        let Ok(ft) = entry.file_type() else { continue };
        if !ft.is_dir() || ft.is_symlink() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') || name.starts_with('$') {
            continue;
        }
        folders.push(FolderChoice {
            name,
            path: strip_verbatim_prefix(&entry.path()),
        });
    }
    folders.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    Ok((parent, folders))
}

// MARK: - Windows Startup Auto-Launch (HKCU\Software\Microsoft\Windows\CurrentVersion\Run)

#[cfg(windows)]
pub fn is_autostart_enabled() -> bool {
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::ptr;

    type Hkey = isize;
    const HKEY_CURRENT_USER: Hkey = -2147483647isize; // 0x80000001
    const KEY_READ: u32 = 0x20019;

    #[link(name = "advapi32")]
    extern "system" {
        fn RegOpenKeyExW(
            hkey: Hkey,
            subkey: *const u16,
            options: u32,
            sam: u32,
            result: *mut Hkey,
        ) -> i32;
        fn RegQueryValueExW(
            hkey: Hkey,
            value_name: *const u16,
            reserved: *mut u32,
            val_type: *mut u32,
            data: *mut u8,
            data_len: *mut u32,
        ) -> i32;
        fn RegCloseKey(hkey: Hkey) -> i32;
    }

    let to_wide = |s: &str| -> Vec<u16> {
        OsStr::new(s).encode_wide().chain(std::iter::once(0)).collect()
    };
    let subkey = to_wide(r"Software\Microsoft\Windows\CurrentVersion\Run");
    let name = to_wide("NewExplorerCompanion");
    let mut hkey: Hkey = 0;
    unsafe {
        if RegOpenKeyExW(HKEY_CURRENT_USER, subkey.as_ptr(), 0, KEY_READ, &mut hkey) != 0 {
            return false;
        }
        let mut len: u32 = 0;
        let status = RegQueryValueExW(
            hkey,
            name.as_ptr(),
            ptr::null_mut(),
            ptr::null_mut(),
            ptr::null_mut(),
            &mut len,
        );
        RegCloseKey(hkey);
        status == 0 && len > 0
    }
}

#[cfg(windows)]
pub fn set_autostart_enabled(enable: bool) -> io::Result<()> {
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;

    type Hkey = isize;
    const HKEY_CURRENT_USER: Hkey = -2147483647isize; // 0x80000001
    const KEY_SET_VALUE: u32 = 0x0002;
    const REG_SZ: u32 = 1;

    #[link(name = "advapi32")]
    extern "system" {
        fn RegOpenKeyExW(
            hkey: Hkey,
            subkey: *const u16,
            options: u32,
            sam: u32,
            result: *mut Hkey,
        ) -> i32;
        fn RegSetValueExW(
            hkey: Hkey,
            value_name: *const u16,
            reserved: u32,
            val_type: u32,
            data: *const u8,
            cb_data: u32,
        ) -> i32;
        fn RegDeleteValueW(hkey: Hkey, value_name: *const u16) -> i32;
        fn RegCloseKey(hkey: Hkey) -> i32;
    }

    let to_wide = |s: &str| -> Vec<u16> {
        OsStr::new(s).encode_wide().chain(std::iter::once(0)).collect()
    };
    let subkey = to_wide(r"Software\Microsoft\Windows\CurrentVersion\Run");
    let name = to_wide("NewExplorerCompanion");
    let mut hkey: Hkey = 0;
    unsafe {
        let open_rc = RegOpenKeyExW(HKEY_CURRENT_USER, subkey.as_ptr(), 0, KEY_SET_VALUE, &mut hkey);
        if open_rc != 0 {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                format!("Failed to open Windows Run registry key (error {open_rc})"),
            ));
        }
        let status = if enable {
            let exe = env::current_exe().unwrap_or_else(|_| PathBuf::from("newexplorer-companion.exe"));
            let cmd = format!("\"{}\" --background", strip_verbatim_prefix(&exe));
            let wide_cmd = to_wide(&cmd);
            RegSetValueExW(
                hkey,
                name.as_ptr(),
                0,
                REG_SZ,
                wide_cmd.as_ptr() as *const u8,
                (wide_cmd.len() * 2) as u32,
            )
        } else {
            let rc = RegDeleteValueW(hkey, name.as_ptr());
            if rc == 2 { 0 } else { rc } // ERROR_FILE_NOT_FOUND is fine
        };
        RegCloseKey(hkey);
        if status == 0 {
            Ok(())
        } else {
            Err(io::Error::new(
                io::ErrorKind::Other,
                format!("Registry update failed with code {status}"),
            ))
        }
    }
}

#[cfg(not(windows))]
pub fn is_autostart_enabled() -> bool {
    false
}

#[cfg(not(windows))]
pub fn set_autostart_enabled(_enable: bool) -> io::Result<()> {
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::crypto::generate_hex_id;

    #[test]
    fn config_roundtrip_and_folder_listing_work() {
        let dir = env::temp_dir().join(format!("nx-cfg-{}", generate_hex_id().unwrap()));
        let sub = dir.join("SharedFiles");
        fs::create_dir_all(sub.join("PhotosBackup")).unwrap();
        let cfg_file = dir.join("config.json");

        let cfg = AppConfig {
            shared_root: sub.clone(),
            lan_enabled: false,
            lan_port: 9088,
            ui_port: 9089,
            lan_token: "ABCD-1234-EFGH".to_string(),
        };
        cfg.save(&cfg_file).unwrap();

        let loaded = AppConfig::load_or_create(&cfg_file);
        assert_eq!(loaded.shared_root, sub);
        assert!(!loaded.lan_enabled);
        assert_eq!(loaded.lan_port, 9088);
        assert_eq!(loaded.ui_port, 9089);
        assert_eq!(loaded.lan_token, "ABCD-1234-EFGH");

        let (_, subdirs) = list_pc_subdirs(&sub).unwrap();
        assert_eq!(subdirs.len(), 1);
        assert_eq!(subdirs[0].name, "PhotosBackup");

        let _ = fs::remove_dir_all(&dir);
    }
}
