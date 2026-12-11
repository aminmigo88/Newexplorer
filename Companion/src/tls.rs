//! HTTPS for "Share over Wi-Fi". The Companion makes its own certificate the first time it runs and keeps
//! it next to its settings, so its fingerprint stays the same. The iPhone app asks once to trust that
//! fingerprint and then accepts only this certificate. Loopback (the USB tunnel and this PC) stays plain HTTP.

use std::cell::RefCell;
use std::fs;
use std::io::{self, Read, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::Arc;

use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use rustls::{ServerConfig, ServerConnection, StreamOwned};

use crate::crypto::Sha256;

const CERT_FILE: &str = "companion-tls-cert.der";
const KEY_FILE: &str = "companion-tls-key.der";

/// The first byte of a TLS connection (a handshake record).
pub(crate) const TLS_HANDSHAKE: u8 = 0x16;

pub struct CompanionTls {
    config: Arc<ServerConfig>,
    fingerprint: String,
}

impl CompanionTls {
    /// Reads the certificate kept in `dir`, or makes one and keeps it there.
    pub fn load_or_create(dir: &Path) -> io::Result<Self> {
        let cert_path = dir.join(CERT_FILE);
        let key_path = dir.join(KEY_FILE);
        if let (Ok(cert), Ok(key)) = (fs::read(&cert_path), fs::read(&key_path)) {
            if let Ok(tls) = Self::from_der(cert, key) {
                return Ok(tls);
            }
        }
        let made = rcgen::generate_simple_self_signed(vec!["newexplorer-companion".to_string()])
            .map_err(|e| io::Error::new(io::ErrorKind::Other, format!("could not make a certificate: {e}")))?;
        let cert = made.cert.der().to_vec();
        let key = made.key_pair.serialize_der();
        fs::create_dir_all(dir)?;
        write_private(&key_path, &key)?;
        fs::write(&cert_path, &cert)?;
        Self::from_der(cert, key)
    }

    fn from_der(cert: Vec<u8>, key: Vec<u8>) -> io::Result<Self> {
        let fingerprint = fingerprint(&cert);
        // ring's provider has no post-quantum key exchange, which rustls now warns about; aws-lc-rs would add
        // CMake and NASM to the Windows build. X25519 is what the iPhone offers first anyway.
        #[allow(deprecated)]
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let config = ServerConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .and_then(|b| {
                b.with_no_client_auth().with_single_cert(
                    vec![CertificateDer::from(cert)],
                    PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key)),
                )
            })
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, format!("bad certificate: {e}")))?;
        Ok(Self { config: Arc::new(config), fingerprint })
    }

    /// SHA-256 of the certificate, as the iPhone app shows it: upper-case hex pairs joined by colons.
    pub fn fingerprint(&self) -> &str {
        &self.fingerprint
    }

    pub(crate) fn accept(&self, stream: TcpStream) -> io::Result<Conn> {
        let conn = ServerConnection::new(self.config.clone())
            .map_err(|e| io::Error::new(io::ErrorKind::Other, e.to_string()))?;
        Ok(Conn::Tls(Rc::new(RefCell::new(StreamOwned::new(conn, stream)))))
    }
}

/// The folder the certificate is kept in: next to the settings file.
pub fn default_dir(config_path: &Path) -> PathBuf {
    config_path.parent().map(Path::to_path_buf).unwrap_or_else(|| PathBuf::from("."))
}

pub(crate) fn fingerprint(der: &[u8]) -> String {
    let mut hash = Sha256::new();
    hash.update(der);
    hash.finalize().iter().map(|b| format!("{b:02X}")).collect::<Vec<_>>().join(":")
}

fn write_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        let mut f = fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(path)?;
        f.write_all(bytes)
    }
    #[cfg(not(unix))]
    {
        fs::write(path, bytes)
    }
}

/// One connection, plain or TLS. A request is read and its answer written on the same thread, so the
/// reading and writing halves of a TLS connection share it.
pub(crate) enum Conn {
    Plain(TcpStream),
    Tls(Rc<RefCell<StreamOwned<ServerConnection, TcpStream>>>),
}

impl Conn {
    pub(crate) fn try_clone(&self) -> io::Result<Conn> {
        match self {
            Conn::Plain(s) => Ok(Conn::Plain(s.try_clone()?)),
            Conn::Tls(s) => Ok(Conn::Tls(s.clone())),
        }
    }

    /// Runs `f` on the network socket under the connection itself (not a copy: on Windows a copied
    /// socket keeps its own blocking mode and timeouts).
    pub(crate) fn with_socket<R>(&self, f: impl FnOnce(&TcpStream) -> R) -> R {
        match self {
            Conn::Plain(s) => f(s),
            Conn::Tls(s) => f(&s.borrow().sock),
        }
    }

    /// Ends a TLS connection properly; a plain one just closes.
    pub(crate) fn finish(&self) {
        if let Conn::Tls(s) = self {
            let mut s = s.borrow_mut();
            s.conn.send_close_notify();
            let StreamOwned { conn, sock } = &mut *s;
            let _ = conn.complete_io(sock);
        }
    }
}

impl Read for Conn {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        match self {
            Conn::Plain(s) => s.read(buf),
            Conn::Tls(s) => s.borrow_mut().read(buf),
        }
    }
}

impl Write for Conn {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self {
            Conn::Plain(s) => s.write(buf),
            Conn::Tls(s) => s.borrow_mut().write(buf),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match self {
            Conn::Plain(s) => s.flush(),
            Conn::Tls(s) => s.borrow_mut().flush(),
        }
    }
}
