//! Pure-Rust Apple `usbmuxd` client (Windows TCP `127.0.0.1:27015` & Unix `/var/run/usbmuxd`)
//! plus loopback test transport for CI/simulator verification.

use std::io::{self, Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::Duration;

#[cfg(unix)]
use std::os::unix::net::UnixStream;

pub const DEFAULT_IPHONE_USB_PORT: u16 = 27889;
pub const DEFAULT_REVERSE_USB_PORT: u16 = 27890;

const USBMUX_VERSION_PLIST: u32 = 1;
const USBMUX_MSG_PLIST: u32 = 8;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UsbDevice {
    pub device_id: u32,
    pub serial: String,
    pub connection_type: String,
}

#[derive(Debug, Clone)]
pub enum UsbTransport {
    Usbmuxd,
    Loopback {
        host: String,
        iphone_port: u16,
        reverse_port: u16,
    },
}

#[derive(Debug)]
pub enum UsbError {
    NoDriver(String),
    PortRefused(i64),
    Protocol(String),
    Io(io::Error),
}

impl std::fmt::Display for UsbError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            UsbError::NoDriver(msg) => write!(f, "{msg}"),
            UsbError::PortRefused(code) => write!(f, "iPhone USB mode not open (code {code})"),
            UsbError::Protocol(msg) => write!(f, "usbmuxd protocol error: {msg}"),
            UsbError::Io(e) => write!(f, "{e}"),
        }
    }
}

/// Bidirectional stream connected either through Apple `usbmuxd` (TCP on Windows, Unix socket on
/// macOS/Linux) or directly to loopback in automated tests.
pub enum UsbStream {
    Tcp(TcpStream),
    #[cfg(unix)]
    Unix(UnixStream),
}

impl UsbStream {
    pub fn try_clone(&self) -> io::Result<Self> {
        match self {
            UsbStream::Tcp(s) => Ok(UsbStream::Tcp(s.try_clone()?)),
            #[cfg(unix)]
            UsbStream::Unix(s) => Ok(UsbStream::Unix(s.try_clone()?)),
        }
    }

    pub fn set_read_timeout(&self, dur: Option<Duration>) -> io::Result<()> {
        match self {
            UsbStream::Tcp(s) => s.set_read_timeout(dur),
            #[cfg(unix)]
            UsbStream::Unix(s) => s.set_read_timeout(dur),
        }
    }

    pub fn set_write_timeout(&self, dur: Option<Duration>) -> io::Result<()> {
        match self {
            UsbStream::Tcp(s) => s.set_write_timeout(dur),
            #[cfg(unix)]
            UsbStream::Unix(s) => s.set_write_timeout(dur),
        }
    }

    pub fn shutdown_write(&self) {
        use std::net::Shutdown;
        match self {
            UsbStream::Tcp(s) => {
                let _ = s.shutdown(Shutdown::Write);
            }
            #[cfg(unix)]
            UsbStream::Unix(s) => {
                let _ = s.shutdown(Shutdown::Write);
            }
        }
    }

    pub fn shutdown_both(&self) {
        use std::net::Shutdown;
        match self {
            UsbStream::Tcp(s) => {
                let _ = s.shutdown(Shutdown::Both);
            }
            #[cfg(unix)]
            UsbStream::Unix(s) => {
                let _ = s.shutdown(Shutdown::Both);
            }
        }
    }
}

impl Read for UsbStream {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        match self {
            UsbStream::Tcp(s) => s.read(buf),
            #[cfg(unix)]
            UsbStream::Unix(s) => s.read(buf),
        }
    }
}

impl Write for UsbStream {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self {
            UsbStream::Tcp(s) => s.write(buf),
            #[cfg(unix)]
            UsbStream::Unix(s) => s.write(buf),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match self {
            UsbStream::Tcp(s) => s.flush(),
            #[cfg(unix)]
            UsbStream::Unix(s) => s.flush(),
        }
    }
}

/// Convert a TCP port number to Apple `usbmuxd` `PortNumber` format (network byte order / big-endian
/// stored inside an integer, i.e. `htons(port)`).
pub fn usbmux_port_number(port: u16) -> u16 {
    port.to_be()
}

pub fn encode_plist_packet(tag: u32, plist_xml: &str) -> Vec<u8> {
    let payload = plist_xml.as_bytes();
    let total_len = (16 + payload.len()) as u32;
    let mut out = Vec::with_capacity(total_len as usize);
    out.extend_from_slice(&total_len.to_le_bytes());
    out.extend_from_slice(&USBMUX_VERSION_PLIST.to_le_bytes());
    out.extend_from_slice(&USBMUX_MSG_PLIST.to_le_bytes());
    out.extend_from_slice(&tag.to_le_bytes());
    out.extend_from_slice(payload);
    out
}

fn read_plist_packet(stream: &mut UsbStream) -> Result<(u32, String), UsbError> {
    let mut hdr = [0u8; 16];
    stream.read_exact(&mut hdr).map_err(UsbError::Io)?;
    let total_len = u32::from_le_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as usize;
    let tag = u32::from_le_bytes([hdr[12], hdr[13], hdr[14], hdr[15]]);
    if total_len < 16 || total_len > 4 * 1024 * 1024 {
        return Err(UsbError::Protocol(format!(
            "Invalid usbmuxd packet length: {total_len}"
        )));
    }
    let mut payload = vec![0u8; total_len - 16];
    stream.read_exact(&mut payload).map_err(UsbError::Io)?;
    let xml = String::from_utf8(payload)
        .map_err(|_| UsbError::Protocol("Non-UTF-8 plist response".to_string()))?;
    Ok((tag, xml))
}

fn open_usbmuxd() -> Result<UsbStream, UsbError> {
    #[cfg(windows)]
    {
        let addr: SocketAddr = "127.0.0.1:27015".parse().unwrap();
        match TcpStream::connect_timeout(&addr, Duration::from_secs(2)) {
            Ok(s) => {
                let _ = s.set_nodelay(true);
                let _ = s.set_read_timeout(Some(Duration::from_secs(4)));
                let _ = s.set_write_timeout(Some(Duration::from_secs(4)));
                Ok(UsbStream::Tcp(s))
            }
            Err(_) => Err(UsbError::NoDriver(
                "Apple Mobile Device Service (usbmuxd) is not running. Install the free 'Apple Devices' app from the Microsoft Store once."
                    .to_string(),
            )),
        }
    }
    #[cfg(unix)]
    {
        match UnixStream::connect("/var/run/usbmuxd") {
            Ok(s) => {
                let _ = s.set_read_timeout(Some(Duration::from_secs(4)));
                let _ = s.set_write_timeout(Some(Duration::from_secs(4)));
                Ok(UsbStream::Unix(s))
            }
            Err(_) => Err(UsbError::NoDriver(
                "usbmuxd socket (/var/run/usbmuxd) is not available.".to_string(),
            )),
        }
    }
}

pub fn list_usb_devices(transport: &UsbTransport) -> Result<Vec<UsbDevice>, UsbError> {
    match transport {
        UsbTransport::Loopback { .. } => Ok(vec![UsbDevice {
            device_id: 1,
            serial: "LOOPBACK-SIMULATOR".to_string(),
            connection_type: "USB".to_string(),
        }]),
        UsbTransport::Usbmuxd => {
            let mut stream = open_usbmuxd()?;
            let req = concat!(
                "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n",
                "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n",
                "<plist version=\"1.0\">\n",
                "<dict>\n",
                "  <key>ClientVersionString</key><string>NewExplorerCompanion/",
                env!("CARGO_PKG_VERSION"),
                "</string>\n",
                "  <key>MessageType</key><string>ListDevices</string>\n",
                "  <key>ProgName</key><string>NewExplorerCompanion</string>\n",
                "  <key>kLibUSBMuxVersion</key><integer>3</integer>\n",
                "</dict>\n",
                "</plist>"
            );
            let pkt = encode_plist_packet(1, req);
            stream.write_all(&pkt).map_err(UsbError::Io)?;
            stream.flush().map_err(UsbError::Io)?;
            let (_, xml) = read_plist_packet(&mut stream)?;
            Ok(parse_device_list_plist(&xml))
        }
    }
}

pub fn connect_device_port(
    transport: &UsbTransport,
    device_id: u32,
    port: u16,
) -> Result<UsbStream, UsbError> {
    match transport {
        UsbTransport::Loopback {
            host,
            iphone_port,
            reverse_port,
        } => {
            let mapped = if port == DEFAULT_IPHONE_USB_PORT {
                *iphone_port
            } else if port == DEFAULT_REVERSE_USB_PORT {
                *reverse_port
            } else {
                port
            };
            let addr: SocketAddr = format!("{host}:{mapped}")
                .parse()
                .map_err(|_| UsbError::Protocol("Invalid loopback address".to_string()))?;
            let s = TcpStream::connect_timeout(&addr, Duration::from_secs(2))
                .map_err(|_| UsbError::PortRefused(3))?;
            let _ = s.set_nodelay(true);
            Ok(UsbStream::Tcp(s))
        }
        UsbTransport::Usbmuxd => {
            let mut stream = open_usbmuxd()?;
            let swapped_port = usbmux_port_number(port);
            let ver = env!("CARGO_PKG_VERSION");
            let req = format!(
                r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>ClientVersionString</key><string>NewExplorerCompanion/{ver}</string>
  <key>DeviceID</key><integer>{device_id}</integer>
  <key>MessageType</key><string>Connect</string>
  <key>PortNumber</key><integer>{swapped_port}</integer>
  <key>ProgName</key><string>NewExplorerCompanion</string>
  <key>kLibUSBMuxVersion</key><integer>3</integer>
</dict>
</plist>"#
            );
            let pkt = encode_plist_packet(2, &req);
            stream.write_all(&pkt).map_err(UsbError::Io)?;
            stream.flush().map_err(UsbError::Io)?;
            let (_, xml) = read_plist_packet(&mut stream)?;
            match parse_result_number(&xml) {
                Some(0) => {
                    let _ = stream.set_read_timeout(Some(Duration::from_secs(60)));
                    let _ = stream.set_write_timeout(Some(Duration::from_secs(60)));
                    Ok(stream)
                }
                Some(code) => Err(UsbError::PortRefused(code)),
                None => Err(UsbError::Protocol("Missing Result Number in Connect reply".to_string())),
            }
        }
    }
}

/// Parse `<key>Number</key><integer>N</integer>` from an Apple `usbmuxd` `Result` XML plist.
pub fn parse_result_number(xml: &str) -> Option<i64> {
    extract_plist_tag_after_key(xml, "Number", "integer")?.trim().parse::<i64>().ok()
}

/// Parse attached USB iOS devices from an Apple `usbmuxd` `ListDevices` XML plist.
/// Filters strictly to `ConnectionType == "USB"` (excluding Wi-Fi/Network entries).
pub fn parse_device_list_plist(xml: &str) -> Vec<UsbDevice> {
    let mut devices = Vec::new();
    let Some(arr_start) = xml.find("<array>") else {
        return devices;
    };
    let rest = &xml[arr_start..];
    let Some(arr_end) = rest.find("</array>") else {
        return devices;
    };
    let body = &rest[..arr_end];

    // Walk top-level <dict>...</dict> entries inside <array> using nesting depth because each
    // device entry contains a nested <key>Properties</key><dict>...</dict>.
    let bytes = body.as_bytes();
    let mut pos = 0usize;
    let mut depth = 0usize;
    let mut entry_start: Option<usize> = None;

    while pos < bytes.len() {
        if body[pos..].starts_with("<dict>") {
            if depth == 0 {
                entry_start = Some(pos);
            }
            depth += 1;
            pos += 6;
        } else if body[pos..].starts_with("</dict>") {
            if depth > 0 {
                depth -= 1;
                if depth == 0 {
                    if let Some(start) = entry_start.take() {
                        let block = &body[start..pos + 7];
                        let dev_id = extract_plist_tag_after_key(block, "DeviceID", "integer")
                            .and_then(|s| s.trim().parse::<u32>().ok());
                        let conn_type =
                            extract_plist_tag_after_key(block, "ConnectionType", "string")
                                .unwrap_or_default();
                        let serial = extract_plist_tag_after_key(block, "SerialNumber", "string")
                            .unwrap_or_default();
                        if let Some(device_id) = dev_id {
                            if conn_type.eq_ignore_ascii_case("USB") {
                                devices.push(UsbDevice {
                                    device_id,
                                    serial,
                                    connection_type: conn_type,
                                });
                            }
                        }
                    }
                }
            }
            pos += 7;
        } else {
            pos += 1;
        }
    }
    devices
}

fn extract_plist_tag_after_key(xml: &str, key: &str, value_tag: &str) -> Option<String> {
    let needle = format!("<key>{key}</key>");
    let key_pos = xml.find(&needle)?;
    let after = &xml[key_pos + needle.len()..];
    let open = format!("<{value_tag}>");
    let close = format!("</{value_tag}>");
    let trimmed = after.trim_start();
    if !trimmed.starts_with(&open) {
        return None;
    }
    let val_start = open.len();
    let val_end = trimmed[val_start..].find(&close)?;
    Some(trimmed[val_start..val_start + val_end].to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn usbmux_port_uses_network_byte_order() {
        // 80 (0x0050) -> 0x5000 (20480)
        assert_eq!(usbmux_port_number(80), 0x5000);
        // 27889 (0x6CF1) -> 0xF16C (61804)
        assert_eq!(usbmux_port_number(27889), 0xF16C);
        assert_eq!(usbmux_port_number(27890), 0xF26C);
    }

    #[test]
    fn plist_packet_framing_and_parsing_work() {
        let pkt = encode_plist_packet(7, "<plist/>");
        assert_eq!(pkt.len(), 16 + 8);
        assert_eq!(u32::from_le_bytes([pkt[0], pkt[1], pkt[2], pkt[3]]), 24);
        assert_eq!(u32::from_le_bytes([pkt[4], pkt[5], pkt[6], pkt[7]]), 1);
        assert_eq!(u32::from_le_bytes([pkt[8], pkt[9], pkt[10], pkt[11]]), 8);
        assert_eq!(u32::from_le_bytes([pkt[12], pkt[13], pkt[14], pkt[15]]), 7);

        let result_xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>MessageType</key><string>Result</string>
  <key>Number</key><integer>0</integer>
</dict></plist>"#;
        assert_eq!(parse_result_number(result_xml), Some(0));

        let err_xml = r#"<plist><dict><key>MessageType</key><string>Result</string><key>Number</key><integer>3</integer></dict></plist>"#;
        assert_eq!(parse_result_number(err_xml), Some(3));

        let list_xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>DeviceList</key>
  <array>
    <dict>
      <key>DeviceID</key><integer>4</integer>
      <key>MessageType</key><string>Attached</string>
      <key>Properties</key>
      <dict>
        <key>ConnectionType</key><string>Network</string>
        <key>DeviceID</key><integer>4</integer>
        <key>SerialNumber</key><string>WIFI-ONLY-DEVICE</string>
      </dict>
    </dict>
    <dict>
      <key>DeviceID</key><integer>9</integer>
      <key>MessageType</key><string>Attached</string>
      <key>Properties</key>
      <dict>
        <key>ConnectionType</key><string>USB</string>
        <key>DeviceID</key><integer>9</integer>
        <key>SerialNumber</key><string>00008140-001234567890ABCD</string>
      </dict>
    </dict>
  </array>
</dict></plist>"#;
        let devs = parse_device_list_plist(list_xml);
        assert_eq!(devs.len(), 1);
        assert_eq!(devs[0].device_id, 9);
        assert_eq!(devs[0].serial, "00008140-001234567890ABCD");
        assert_eq!(devs[0].connection_type, "USB");
    }
}
