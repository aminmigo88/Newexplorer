//! NewExplorer Companion — tiny portable zero-dependency WebDAV + Fast Companion server.
//!
//! Run on Windows, macOS, or Linux:
//!   newexplorer-companion --root D:\Shared
//!
//! Connects cleanly from NewExplorer on iPhone via "Connect to WebDAV / Companion" with automatic
//! fast-extension detection (parallel 4-stream downloads/uploads, JSON listing, server-side search,
//! folder measurement, and SHA-256 verification) while remaining 100% compatible with standard WebDAV.

mod crypto;
mod fs_ops;
mod protocol;
mod server;

use std::env;
use std::fs;
use std::net::{IpAddr, UdpSocket};
use std::path::PathBuf;
use std::process;

use crypto::generate_pairing_token;
use server::{AuthMode, CompanionServer, ServerConfig, COMPANION_VERSION};

fn print_help() {
    println!(
        "NewExplorer Companion v{COMPANION_VERSION} — Portable WebDAV + Fast LAN Companion\n\n\
         USAGE:\n\
           newexplorer-companion [OPTIONS]\n\n\
         OPTIONS:\n\
           --root <DIR>               Folder to share (default: current directory)\n\
           --bind <IP>                Listen address (default: 0.0.0.0)\n\
           --port <PORT>              Listen port (default: 8088; use 0 for auto)\n\
           --token <SECRET>           Access token (default: auto-generated random PIN)\n\
           --user <NAME>              Enable HTTP Basic auth username (requires --password)\n\
           --password <PASS>          Enable HTTP Basic auth password (requires --user)\n\
           --allow-anonymous          Disable authentication (trusted private LAN only)\n\
           --disable-fast-extensions  Serve standard RFC 4918 WebDAV only (for A/B testing)\n\
           --ready-file <PATH>        Write PORT=<n> once listening (for automation/tests)\n\
           -v, --version              Print version\n\
           -h, --help                 Print this help"
    );
}

fn detect_local_ip() -> Option<String> {
    let sock = UdpSocket::bind("0.0.0.0:0").ok()?;
    // Does not send any packets; asks the OS routing table which local IP faces the LAN.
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
    "NewExplorer-Host".to_string()
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let mut root: Option<PathBuf> = None;
    let mut bind = "0.0.0.0".to_string();
    let mut port: u16 = 8088;
    let mut token: Option<String> = None;
    let mut user: Option<String> = None;
    let mut password: Option<String> = None;
    let mut allow_anonymous = false;
    let mut fast_extensions = true;
    let mut ready_file: Option<PathBuf> = None;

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
            "--root" => {
                i += 1;
                root = args.get(i).map(PathBuf::from);
            }
            "--bind" => {
                i += 1;
                if let Some(v) = args.get(i) {
                    bind = v.clone();
                }
            }
            "--port" => {
                i += 1;
                match args.get(i).and_then(|v| v.parse::<u16>().ok()) {
                    Some(p) => port = p,
                    None => {
                        eprintln!("error: invalid --port value");
                        process::exit(2);
                    }
                }
            }
            "--token" => {
                i += 1;
                token = args.get(i).cloned();
            }
            "--user" => {
                i += 1;
                user = args.get(i).cloned();
            }
            "--password" => {
                i += 1;
                password = args.get(i).cloned();
            }
            "--allow-anonymous" => {
                allow_anonymous = true;
            }
            "--disable-fast-extensions" => {
                fast_extensions = false;
            }
            "--ready-file" => {
                i += 1;
                ready_file = args.get(i).map(PathBuf::from);
            }
            other => {
                // Allow a single positional folder path for drag-and-drop onto the .exe on Windows!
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

    let root_dir = root.unwrap_or_else(|| env::current_dir().unwrap_or_else(|_| PathBuf::from(".")));
    let canonical = match fs::canonicalize(&root_dir) {
        Ok(p) if p.is_dir() => p,
        Ok(_) => {
            eprintln!("error: '{}' is not a directory", root_dir.display());
            process::exit(1);
        }
        Err(e) => {
            eprintln!("error: cannot open '{}': {e}", root_dir.display());
            process::exit(1);
        }
    };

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
            _ => generate_pairing_token().unwrap_or_else(|e| {
                eprintln!("error: could not generate secure token: {e}");
                process::exit(1);
            }),
        };
        AuthMode::Token(secret)
    };

    let root_name = canonical
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("Shared")
        .to_string();
    let hostname = detect_hostname();
    let cfg = ServerConfig {
        root: canonical.clone(),
        root_name: root_name.clone(),
        hostname: hostname.clone(),
        auth: auth.clone(),
        fast_extensions,
        max_streams: 4,
    };

    let bind_addr = format!("{bind}:{port}");
    let srv = match CompanionServer::bind(&bind_addr, cfg) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("error: failed to bind {bind_addr}: {e}");
            process::exit(1);
        }
    };
    let actual_addr = srv.local_addr();
    let display_ip = if actual_addr.ip().is_unspecified() {
        detect_local_ip().unwrap_or_else(|| "127.0.0.1".to_string())
    } else {
        actual_addr.ip().to_string()
    };

    println!("NewExplorer Companion v{COMPANION_VERSION}");
    println!("  Host:   {hostname}");
    println!("  Folder: {}", canonical.display());
    println!(
        "  Mode:   {}",
        if fast_extensions {
            "WebDAV + Fast Companion (4-stream parallel I/O, JSON list, search, SHA-256)"
        } else {
            "Standard WebDAV only"
        }
    );
    println!("  URL:    http://{display_ip}:{}", actual_addr.port());
    match &auth {
        AuthMode::Token(tok) => {
            println!("  Token:  {tok}");
            println!("  (In NewExplorer: Connect to WebDAV / Companion -> paste URL & Token)");
        }
        AuthMode::Basic { username, .. } => {
            println!("  Auth:   Basic (user: {username})");
        }
        AuthMode::Anonymous => {
            println!("  Auth:   NONE (anonymous LAN mode)");
        }
    }
    println!("Press Ctrl+C to stop.");

    if let Some(path) = ready_file {
        let _ = fs::write(&path, format!("PORT={}\n", actual_addr.port()));
    }

    if let Err(e) = srv.serve() {
        eprintln!("server error: {e}");
        process::exit(1);
    }
}
