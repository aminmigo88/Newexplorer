//! NewExplorer Companion v1.0.52 — Zero-CLI Wired USB + Fast LAN Companion for NewExplorer.
//!
//! Double-click `newexplorer-companion.exe` on Windows (no CMD/PowerShell needed!):
//!   - Runs quietly in the Windows System Tray and opens a standalone WebView2 desktop window.
//!   - Direction 1 (Laptop -> iPhone over USB): browse, search, preview, save & ZIP iPhone Photos
//!     and Files with no MTP/DCIM mess.
//!   - Direction 2 (iPhone -> Laptop over USB): automatically shares your chosen Windows folder
//!     back into NewExplorer's two-pane UI over the same USB-C cable (4-stream parallel speed,
//!     even with Wi-Fi off).
//!   - One-click "Start automatically with Windows" toggle in both the tray menu and desktop UI.
//!
//! Advanced CLI flags (`--root`, `--port`, `--token`, `--ready-file`, `--usb-loopback-host`)
//! remain supported for headless servers and automated testing.

mod config;
mod crypto;
mod fs_ops;
mod phone_tunnel;
mod protocol;
mod self_update;
mod server;
mod thumbs;
mod tls;
mod usb_bridge;
mod usbmux;
mod windows_tray;
#[cfg(windows)]
mod desktop_window;

use std::env;
use std::fs;
use std::net::{IpAddr, UdpSocket};
use std::path::PathBuf;
use std::process;
use std::sync::atomic::AtomicBool;
use std::sync::{Arc, RwLock};
use std::thread;
use std::time::Duration;

use config::{strip_verbatim_prefix, AppConfig};
use crypto::generate_pairing_token;
use self_update::SelfUpdateTarget;
use server::{AuthMode, CompanionServer, ServerConfig, COMPANION_VERSION};
use usb_bridge::{is_existing_instance_running, UsbBridge, UsbBridgeConfig};
use usbmux::{UsbTransport, DEFAULT_IPHONE_USB_PORT, DEFAULT_REVERSE_USB_PORT};

fn print_help() {
    println!(
        "NewExplorer Companion v{COMPANION_VERSION} — Zero-CLI Wired USB + WebDAV Fast Companion\n\n\
         ZERO-CLI USAGE (Windows):\n\
           Double-click newexplorer-companion.exe (opens desktop window + System Tray icon).\n\n\
         CLI / ADVANCED OPTIONS:\n\
           --root <DIR>               Folder to share (default: saved config / Downloads)\n\
           --bind <IP>                LAN WebDAV listen address (default: 0.0.0.0)\n\
           --port <PORT>              LAN WebDAV listen port (default: 8088; use 0 for auto)\n\
           --ui-port <PORT>           Localhost USB Dashboard port (default: 8089)\n\
           --background               Start silently in tray without opening a desktop window\n\
           --no-browser               Do not launch the desktop window (legacy flag)\n\
           --no-usb                   Run LAN WebDAV server only (headless CLI mode)\n\
           --token <SECRET>           Access token (default: persistent random token)\n\
           --user <NAME>              Enable HTTP Basic auth username (requires --password)\n\
           --password <PASS>          Enable HTTP Basic auth password (requires --user)\n\
           --allow-anonymous          Disable authentication (trusted private LAN only)\n\
           --disable-fast-extensions  Serve standard RFC 4918 WebDAV only (for A/B testing)\n\
           --ready-file <PATH>        Write PORT=<n> once listening (for automation/tests)\n\
           --usb-loopback-host <IP>   Use loopback TCP instead of usbmuxd (for automated tests)\n\
           --usb-iphone-port <PORT>   Loopback iPhone server port (default: 27889)\n\
           --usb-reverse-port <PORT>  Loopback reverse tunnel port (default: 27890)\n\
           -v, --version              Print version\n\
           -h, --help                 Print this help"
    );
}

fn detect_local_ip() -> Option<String> {
    let sock = UdpSocket::bind("0.0.0.0:0").ok()?;
    sock.connect("192.0.2.1:80").ok()?;
    match sock.local_addr().ok()?.ip() {
        IpAddr::V4(v4) if !v4.is_loopback() => Some(v4.to_string()),
        _ => None,
    }
}

fn detect_hostname() -> String {
    for key in ["COMPUTERNAME", "HOSTNAME", "HOST"] {
        if let Ok(val) = env::var(key) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
    }
    "Windows-PC".to_string()
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let mut root: Option<PathBuf> = None;
    let mut bind = "0.0.0.0".to_string();
    let mut port: Option<u16> = None;
    let mut ui_port: Option<u16> = None;
    let mut token: Option<String> = None;
    let mut user: Option<String> = None;
    let mut password: Option<String> = None;
    let mut allow_anonymous = false;
    let mut fast_extensions = true;
    let mut ready_file: Option<PathBuf> = None;
    let mut background = false;
    let mut no_browser = false;
    let mut no_usb = false;
    let mut explicit_cli = false;
    let mut loopback_host: Option<String> = None;
    let mut loopback_iphone_port: u16 = DEFAULT_IPHONE_USB_PORT;
    let mut loopback_reverse_port: u16 = DEFAULT_REVERSE_USB_PORT;
    let mut after_update_pid: Option<u32> = None;
    let mut update_test_target: Option<PathBuf> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-h" | "--help" => {
                print_help();
                return;
            }
            "-v" | "--version" => {
                println!("newexplorer-companion {COMPANION_VERSION}");
                return;
            }
            "--background" => {
                background = true;
                no_browser = true;
            }
            "--no-browser" => {
                no_browser = true;
            }
            "--no-usb" => {
                no_usb = true;
                explicit_cli = true;
            }
            "--usb" => {
                no_usb = false;
            }
            "--root" => {
                i += 1;
                root = args.get(i).map(PathBuf::from);
                explicit_cli = true;
            }
            "--bind" => {
                i += 1;
                if let Some(v) = args.get(i) {
                    bind = v.clone();
                }
                explicit_cli = true;
            }
            "--port" => {
                i += 1;
                match args.get(i).and_then(|v| v.parse::<u16>().ok()) {
                    Some(p) => port = Some(p),
                    None => {
                        eprintln!("error: invalid --port value");
                        process::exit(2);
                    }
                }
                explicit_cli = true;
            }
            "--ui-port" => {
                i += 1;
                match args.get(i).and_then(|v| v.parse::<u16>().ok()) {
                    Some(p) => ui_port = Some(p),
                    None => {
                        eprintln!("error: invalid --ui-port value");
                        process::exit(2);
                    }
                }
            }
            "--token" => {
                i += 1;
                token = args.get(i).cloned();
                explicit_cli = true;
            }
            "--user" => {
                i += 1;
                user = args.get(i).cloned();
                explicit_cli = true;
            }
            "--password" => {
                i += 1;
                password = args.get(i).cloned();
                explicit_cli = true;
            }
            "--allow-anonymous" => {
                allow_anonymous = true;
                explicit_cli = true;
            }
            "--disable-fast-extensions" => {
                fast_extensions = false;
                explicit_cli = true;
            }
            "--ready-file" => {
                i += 1;
                ready_file = args.get(i).map(PathBuf::from);
                explicit_cli = true;
                no_browser = true;
            }
            "--usb-loopback-host" => {
                i += 1;
                loopback_host = args.get(i).cloned();
                no_browser = true;
            }
            "--usb-iphone-port" => {
                i += 1;
                if let Some(p) = args.get(i).and_then(|v| v.parse::<u16>().ok()) {
                    loopback_iphone_port = p;
                }
            }
            "--usb-reverse-port" => {
                i += 1;
                if let Some(p) = args.get(i).and_then(|v| v.parse::<u16>().ok()) {
                    loopback_reverse_port = p;
                }
            }
            // Started by an older Companion that installed this one: wait until it has quit.
            "--after-update" => {
                i += 1;
                after_update_pid = args.get(i).and_then(|v| v.parse::<u32>().ok());
            }
            // CI only: accept phone updates into this file instead of replacing the running program.
            "--self-update-test-target" => {
                i += 1;
                update_test_target = args.get(i).map(PathBuf::from);
            }
            other => {
                // Drag-and-drop a folder onto newexplorer-companion.exe updates shared root & opens UI!
                if !other.starts_with('-') && root.is_none() {
                    root = Some(PathBuf::from(other));
                } else {
                    eprintln!("error: unknown argument '{other}' (use --help)");
                    process::exit(2);
                }
            }
        }
        i += 1;
    }

    if let Some(pid) = after_update_pid {
        self_update::wait_for_process_exit(pid, Duration::from_secs(20));
    }

    // Headless CLI mode (used by CI tests or explicit `--root/--port/--token/--ready-file` without loopback USB).
    let gui_tray_mode = !explicit_cli && loopback_host.is_none();

    let cfg_path = AppConfig::default_config_path();
    let mut app_cfg = if gui_tray_mode {
        AppConfig::load_or_create(&cfg_path)
    } else {
        AppConfig {
            shared_root: root
                .clone()
                .unwrap_or_else(|| env::current_dir().unwrap_or_else(|_| PathBuf::from("."))),
            lan_enabled: true,
            lan_port: port.unwrap_or(8088),
            ui_port: ui_port.unwrap_or(8089),
            lan_token: token
                .clone()
                .unwrap_or_else(|| generate_pairing_token().unwrap_or_else(|_| "NEWEXPLORER".into())),
        }
    };

    if let Some(ref dropped_root) = root {
        if let Ok(canon) = fs::canonicalize(dropped_root) {
            if canon.is_dir() {
                app_cfg.shared_root = canon;
                if gui_tray_mode {
                    let _ = app_cfg.save(&cfg_path);
                }
            }
        }
    }

    let chosen_ui_port = ui_port.unwrap_or(app_cfg.ui_port);

    // Zero-CLI single-instance check: if already running in the Windows System Tray,
    // double-clicking the .exe simply opens the desktop dashboard and exits cleanly.
    if gui_tray_mode && is_existing_instance_running(chosen_ui_port) {
        if !background && !no_browser {
            windows_tray::show_existing_dashboard();
        }
        return;
    }

    // Hide the console window when double-clicked from Explorer or launched at Windows Startup.
    if gui_tray_mode {
        windows_tray::detach_console_if_owned();
    }

    let canonical = match fs::canonicalize(&app_cfg.shared_root) {
        Ok(p) if p.is_dir() => p,
        _ => {
            let fallback = AppConfig::default_shared_root();
            fs::canonicalize(&fallback).unwrap_or(fallback)
        }
    };
    app_cfg.shared_root = canonical.clone();

    let auth = if allow_anonymous {
        AuthMode::Anonymous
    } else if let (Some(u), Some(p)) = (user, password) {
        AuthMode::Basic {
            username: u,
            password: p,
        }
    } else {
        let secret = match token {
            Some(t) if !t.is_empty() => t,
            _ => app_cfg.lan_token.clone(),
        };
        AuthMode::Token(secret)
    };

    let reverse_token = match &auth {
        AuthMode::Token(t) => t.clone(),
        _ => generate_pairing_token().unwrap_or_else(|_| "USBSESSION".to_string()),
    };

    let hostname = detect_hostname();
    let shared_root = Arc::new(RwLock::new(canonical.clone()));
    // "Share over Wi-Fi" from the saved settings; command-line servers always share.
    let lan_enabled = Arc::new(AtomicBool::new(!gui_tray_mode || app_cfg.lan_enabled));
    let self_update_target = match update_test_target {
        Some(path) => Some(SelfUpdateTarget {
            exe_path: path,
            relaunch: false,
        }),
        None => SelfUpdateTarget::production(),
    };
    let phone_transfers: server::SharedPhoneTransfers = Default::default();
    let phone_tunnels = phone_tunnel::PhoneTunnels::new();
    // HTTPS for Wi-Fi, with a certificate kept beside the settings so its fingerprint stays the same.
    let tls = match tls::CompanionTls::load_or_create(&tls::default_dir(&cfg_path)) {
        Ok(t) => Some(Arc::new(t)),
        Err(e) => {
            eprintln!("warning: HTTPS is off, Wi-Fi uses plain HTTP: {e}");
            None
        }
    };
    let dav_cfg = ServerConfig {
        phone_transfers: phone_transfers.clone(),
        root: shared_root.clone(),
        hostname: hostname.clone(),
        auth: auth.clone(),
        fast_extensions,
        max_streams: 4,
        lan_enabled: lan_enabled.clone(),
        thumbnails: thumbs::supported(),
        self_update: self_update_target.clone(),
        tls: tls.clone(),
        phone_tunnels: phone_tunnels.clone(),
    };

    let dav_port = port.unwrap_or(app_cfg.lan_port);
    let primary_bind = format!("{bind}:{dav_port}");
    let srv = match CompanionServer::bind(&primary_bind, dav_cfg.clone()) {
        Ok(s) => s,
        Err(e) if gui_tray_mode => {
            // In Zero-CLI mode, never fail to launch just because 8088 is in use — fall back to an ephemeral port!
            CompanionServer::bind("0.0.0.0:0", dav_cfg).unwrap_or_else(|_| {
                eprintln!("error: failed to bind WebDAV server: {e}");
                process::exit(1);
            })
        }
        Err(e) => {
            eprintln!("error: failed to bind {primary_bind}: {e}");
            process::exit(1);
        }
    };

    let actual_dav_addr = srv.local_addr();
    let dav_shutdown = srv.shutdown_handle();
    let display_ip = if actual_dav_addr.ip().is_unspecified() {
        detect_local_ip().unwrap_or_else(|| "127.0.0.1".to_string())
    } else {
        actual_dav_addr.ip().to_string()
    };
    let scheme = if tls.is_some() { "https" } else { "http" };
    let lan_url = format!("{scheme}://{display_ip}:{}", actual_dav_addr.port());
    let lan_fingerprint = tls.as_ref().map(|t| t.fingerprint().to_string()).unwrap_or_default();
    let local_dav_connect = format!("127.0.0.1:{}", actual_dav_addr.port())
        .parse()
        .unwrap();

    // Start the Fast Companion WebDAV server thread.
    let dav_handle = thread::spawn(move || {
        let _ = srv.serve();
    });

    // Listening now, so the build this one replaced is no longer needed.
    if let Some(target) = self_update_target.as_ref().filter(|t| t.relaunch) {
        self_update::cleanup_after_update(target);
    }

    // Start the Bidirectional USB Bridge & Dashboard unless explicitly disabled (`--no-usb` or pure headless `--ready-file` without loopback USB).
    let start_usb = !no_usb && (gui_tray_mode || loopback_host.is_some() || ui_port.is_some());
    let usb_bridge = if start_usb {
        let transport = match loopback_host {
            Some(host) => UsbTransport::Loopback {
                host,
                iphone_port: loopback_iphone_port,
                reverse_port: loopback_reverse_port,
            },
            None => UsbTransport::Usbmuxd,
        };
        let ui_bind = format!("127.0.0.1:{chosen_ui_port}");
        let bridge_cfg = UsbBridgeConfig {
            phone_transfers: phone_transfers.clone(),
            transport,
            local_dav_addr: local_dav_connect,
            reverse_token: reverse_token.clone(),
            hostname: hostname.clone(),
            shared_root: shared_root.clone(),
            config_path: if gui_tray_mode { Some(cfg_path) } else { None },
            app_config: Arc::new(RwLock::new(app_cfg.clone())),
            lan_url: lan_url.clone(),
            lan_token: reverse_token.clone(),
            lan_fingerprint: lan_fingerprint.clone(),
            lan_enabled: lan_enabled.clone(),
            phone_tunnels: phone_tunnels.clone(),
        };
        match UsbBridge::start(&ui_bind, bridge_cfg) {
            Ok(b) => Some(b),
            Err(e) => {
                eprintln!("warning: could not bind USB dashboard on {ui_bind}: {e}");
                None
            }
        }
    } else {
        None
    };

    println!("NewExplorer Companion v{COMPANION_VERSION}");
    println!("  Host:   {hostname}");
    println!("  Folder: {}", strip_verbatim_prefix(&canonical));
    println!(
        "  Mode:   {}",
        if fast_extensions {
            "USB Bridge + WebDAV Fast Companion (4-stream parallel I/O, JSON list, search, SHA-256)"
        } else {
            "Standard WebDAV only"
        }
    );
    println!("  LAN:    {lan_url}");
    if !lan_fingerprint.is_empty() {
        println!("  HTTPS:  SHA-256 {lan_fingerprint}");
    }
    if let Some(ref b) = usb_bridge {
        println!("  USB UI: http://{}", b.ui_addr());
    }
    match &auth {
        AuthMode::Token(tok) => println!("  Token:  {tok}"),
        AuthMode::Basic { username, .. } => println!("  Auth:   Basic (user: {username})"),
        AuthMode::Anonymous => println!("  Auth:   NONE (anonymous LAN mode)"),
    }

    if let Some(path) = ready_file {
        let mut ready_txt = format!("PORT={}\n", actual_dav_addr.port());
        if let Some(ref b) = usb_bridge {
            ready_txt.push_str(&format!("UI_PORT={}\n", b.ui_addr().port()));
        }
        let _ = fs::write(&path, ready_txt);
    }

    if gui_tray_mode {
        if let Some(ref b) = usb_bridge {
            let ui_url = format!("http://127.0.0.1:{}", b.ui_addr().port());
            if !background && !no_browser {
                windows_tray::open_dashboard(&ui_url);
            }
            let bridge_stop = b.shutdown_handle();
            windows_tray::run_tray_loop(ui_url, bridge_stop.clone());
            bridge_stop.store(true, std::sync::atomic::Ordering::SeqCst);
            dav_shutdown.store(true, std::sync::atomic::Ordering::SeqCst);
            return;
        }
    }

    let _ = dav_handle.join();
}
