//! HTTP/1.1 parsing, URL percent-encoding, XML escaping, RFC 1123 dates, and compact JSON helpers.

use std::collections::HashMap;
use std::io::{self, BufRead, BufReader, Read};
use std::time::{SystemTime, UNIX_EPOCH};

pub const MAX_HEADER_BYTES: usize = 64 * 1024;
pub const MAX_SMALL_BODY_BYTES: usize = 1024 * 1024;

#[derive(Debug, Clone)]
pub struct HttpRequestHead {
    pub method: String,
    pub path: String,
    pub query: HashMap<String, String>,
    pub version: String,
    pub headers: HashMap<String, String>,
}

impl HttpRequestHead {
    pub fn header(&self, lower_name: &str) -> Option<&str> {
        self.headers.get(lower_name).map(|s| s.as_str())
    }

    pub fn content_length(&self) -> Option<u64> {
        self.header("content-length")
            .and_then(|v| v.trim().parse::<u64>().ok())
    }

    pub fn is_chunked(&self) -> bool {
        self.header("transfer-encoding")
            .map(|v| v.to_ascii_lowercase().contains("chunked"))
            .unwrap_or(false)
    }

    pub fn wants_keep_alive(&self) -> bool {
        let conn = self
            .header("connection")
            .map(|v| v.to_ascii_lowercase())
            .unwrap_or_default();
        if self.version == "HTTP/1.0" {
            conn.contains("keep-alive")
        } else {
            !conn.contains("close")
        }
    }

    pub fn expects_continue(&self) -> bool {
        self.header("expect")
            .map(|v| v.to_ascii_lowercase().contains("100-continue"))
            .unwrap_or(false)
    }
}

/// Reads an HTTP/1.1 request head from `reader`. Returns `Ok(None)` on clean EOF between requests.
pub fn read_request_head<R: Read>(reader: &mut BufReader<R>) -> io::Result<Option<HttpRequestHead>> {
    let mut request_line = String::new();
    let n = read_line_bounded(reader, &mut request_line, 8192)?;
    if n == 0 {
        return Ok(None);
    }
    let trimmed = request_line.trim_end_matches(['\r', '\n']);
    let mut parts = trimmed.split_whitespace();
    let method = parts
        .next()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "Missing HTTP method"))?
        .to_ascii_uppercase();
    let raw_target = parts
        .next()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "Missing HTTP target"))?
        .to_string();
    let version = parts.next().unwrap_or("HTTP/1.1").to_string();

    let mut headers = HashMap::new();
    let mut total_bytes = n;
    loop {
        let mut line = String::new();
        let read = read_line_bounded(reader, &mut line, 16384)?;
        if read == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "EOF while reading headers",
            ));
        }
        total_bytes += read;
        if total_bytes > MAX_HEADER_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "HTTP headers too large",
            ));
        }
        let line = line.trim_end_matches(['\r', '\n']);
        if line.is_empty() {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            let key = k.trim().to_ascii_lowercase();
            let val = v.trim().to_string();
            headers
                .entry(key)
                .and_modify(|existing: &mut String| {
                    existing.push_str(", ");
                    existing.push_str(&val);
                })
                .or_insert(val);
        }
    }

    let (raw_path, raw_query) = match raw_target.split_once('?') {
        Some((p, q)) => (p, Some(q)),
        None => (raw_target.as_str(), None),
    };
    let path = percent_decode(raw_path).unwrap_or_else(|| raw_path.to_string());
    let mut query = HashMap::new();
    if let Some(q) = raw_query {
        for pair in q.split('&') {
            if pair.is_empty() {
                continue;
            }
            let (k, v) = pair.split_once('=').unwrap_or((pair, ""));
            let dk = percent_decode_query(k).unwrap_or_else(|| k.to_string());
            let dv = percent_decode_query(v).unwrap_or_else(|| v.to_string());
            query.insert(dk, dv);
        }
    }

    Ok(Some(HttpRequestHead {
        method,
        path,
        query,
        version,
        headers,
    }))
}

pub fn read_line_bounded<R: BufRead>(
    reader: &mut R,
    out: &mut String,
    limit: usize,
) -> io::Result<usize> {
    let mut total = 0usize;
    let mut bytes = Vec::new();
    loop {
        let buf = reader.fill_buf()?;
        if buf.is_empty() {
            break;
        }
        if let Some(pos) = buf.iter().position(|&b| b == b'\n') {
            let take = pos + 1;
            if total + take > limit {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "HTTP line exceeds limit",
                ));
            }
            bytes.extend_from_slice(&buf[..take]);
            reader.consume(take);
            total += take;
            break;
        } else {
            let take = buf.len();
            if total + take > limit {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "HTTP line exceeds limit",
                ));
            }
            bytes.extend_from_slice(buf);
            reader.consume(take);
            total += take;
        }
    }
    let s = String::from_utf8(bytes)
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "Invalid UTF-8 in HTTP line"))?;
    out.push_str(&s);
    Ok(total)
}

/// Streams an HTTP request body (either `Content-Length` or `Transfer-Encoding: chunked`) into `sink`.
pub fn stream_request_body<R, F>(
    reader: &mut BufReader<R>,
    head: &HttpRequestHead,
    max_bytes: Option<u64>,
    mut sink: F,
) -> io::Result<u64>
where
    R: Read,
    F: FnMut(&[u8]) -> io::Result<()>,
{
    let mut buf = vec![0u8; 256 * 1024];
    let mut total: u64 = 0;

    if head.is_chunked() {
        loop {
            let mut size_line = String::new();
            let n = read_line_bounded(reader, &mut size_line, 1024)?;
            if n == 0 {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "Unexpected EOF in chunked body",
                ));
            }
            let hex = size_line
                .trim_end_matches(['\r', '\n'])
                .split(';')
                .next()
                .unwrap_or("")
                .trim();
            let mut remaining = u64::from_str_radix(hex, 16).map_err(|_| {
                io::Error::new(io::ErrorKind::InvalidData, "Invalid chunked size header")
            })?;
            if remaining == 0 {
                // Consume trailer headers until empty line.
                loop {
                    let mut trailer = String::new();
                    let tn = read_line_bounded(reader, &mut trailer, 4096)?;
                    if tn == 0 || trailer.trim_end_matches(['\r', '\n']).is_empty() {
                        break;
                    }
                }
                break;
            }
            while remaining > 0 {
                let to_read = (remaining as usize).min(buf.len());
                let got = reader.read(&mut buf[..to_read])?;
                if got == 0 {
                    return Err(io::Error::new(
                        io::ErrorKind::UnexpectedEof,
                        "Unexpected EOF inside chunk",
                    ));
                }
                total += got as u64;
                if let Some(limit) = max_bytes {
                    if total > limit {
                        return Err(io::Error::new(
                            io::ErrorKind::InvalidData,
                            "Request body exceeds limit",
                        ));
                    }
                }
                sink(&buf[..got])?;
                remaining -= got as u64;
            }
            let mut crlf = [0u8; 2];
            reader.read_exact(&mut crlf)?;
            if crlf != *b"\r\n" {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Missing CRLF after chunk",
                ));
            }
        }
        return Ok(total);
    }

    if let Some(mut remaining) = head.content_length() {
        if let Some(limit) = max_bytes {
            if remaining > limit {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "Request body exceeds limit",
                ));
            }
        }
        while remaining > 0 {
            let to_read = (remaining as usize).min(buf.len());
            let got = reader.read(&mut buf[..to_read])?;
            if got == 0 {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "Unexpected EOF reading request body",
                ));
            }
            sink(&buf[..got])?;
            total += got as u64;
            remaining -= got as u64;
        }
    }
    Ok(total)
}

pub fn read_small_body<R: Read>(
    reader: &mut BufReader<R>,
    head: &HttpRequestHead,
) -> io::Result<Vec<u8>> {
    let mut out = Vec::new();
    stream_request_body(reader, head, Some(MAX_SMALL_BODY_BYTES as u64), |chunk| {
        out.extend_from_slice(chunk);
        Ok(())
    })?;
    Ok(out)
}

/// Parses a single HTTP `Range: bytes=start-end` header against `file_size`.
/// Returns `Ok(Some((start, end_inclusive)))`, `Ok(None)` if absent/unsupported, or `Err(())` for 416.
pub fn parse_byte_range(header: Option<&str>, file_size: u64) -> Result<Option<(u64, u64)>, ()> {
    let Some(raw) = header else {
        return Ok(None);
    };
    let trimmed = raw.trim();
    let Some(spec) = trimmed.strip_prefix("bytes=") else {
        return Ok(None);
    };
    if spec.contains(',') {
        // Multi-range not needed; serve full file cleanly.
        return Ok(None);
    }
    if file_size == 0 {
        return Err(());
    }
    let Some((start_s, end_s)) = spec.split_once('-') else {
        return Err(());
    };
    let start_s = start_s.trim();
    let end_s = end_s.trim();
    if start_s.is_empty() {
        // Suffix range: bytes=-N
        let suffix = end_s.parse::<u64>().map_err(|_| ())?;
        if suffix == 0 {
            return Err(());
        }
        let start = file_size.saturating_sub(suffix);
        return Ok(Some((start, file_size - 1)));
    }
    let start = start_s.parse::<u64>().map_err(|_| ())?;
    if start >= file_size {
        return Err(());
    }
    let end = if end_s.is_empty() {
        file_size - 1
    } else {
        let parsed = end_s.parse::<u64>().map_err(|_| ())?;
        if parsed < start {
            return Err(());
        }
        parsed.min(file_size - 1)
    };
    Ok(Some((start, end)))
}

pub fn percent_decode(input: &str) -> Option<String> {
    percent_decode_inner(input, false)
}

pub fn percent_decode_query(input: &str) -> Option<String> {
    percent_decode_inner(input, true)
}

fn percent_decode_inner(input: &str, plus_as_space: bool) -> Option<String> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if plus_as_space && bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
        } else if bytes[i] == b'%' && i + 2 < bytes.len() {
            let hi = from_hex(bytes[i + 1])?;
            let lo = from_hex(bytes[i + 2])?;
            out.push((hi << 4) | lo);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

fn from_hex(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

pub fn percent_encode_path(path: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::with_capacity(path.len() + 8);
    for &b in path.as_bytes() {
        let unreserved = b.is_ascii_alphanumeric()
            || matches!(b, b'-' | b'.' | b'_' | b'~' | b'/');
        if unreserved {
            out.push(b as char);
        } else {
            out.push('%');
            out.push(HEX[(b >> 4) as usize] as char);
            out.push(HEX[(b & 0x0f) as usize] as char);
        }
    }
    out
}

pub fn xml_escape(input: &str) -> String {
    let mut out = String::with_capacity(input.len() + 8);
    for ch in input.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            c => out.push(c),
        }
    }
    out
}

pub fn json_escape(input: &str) -> String {
    use std::fmt::Write as _;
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
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

/// Minimal flat JSON object parser supporting string, integer, boolean, and null values.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum JsonVal {
    Str(String),
    Int(i64),
    Bool(bool),
    Null,
}

pub fn parse_flat_json_object(input: &str) -> Option<HashMap<String, JsonVal>> {
    let bytes = input.as_bytes();
    let mut pos = 0;

    fn skip_ws(b: &[u8], pos: &mut usize) {
        while *pos < b.len() && matches!(b[*pos], b' ' | b'\t' | b'\r' | b'\n') {
            *pos += 1;
        }
    }

    fn parse_str(b: &[u8], pos: &mut usize) -> Option<String> {
        if *pos >= b.len() || b[*pos] != b'"' {
            return None;
        }
        *pos += 1;
        let mut out = String::new();
        while *pos < b.len() {
            let ch = b[*pos];
            *pos += 1;
            if ch == b'"' {
                return Some(out);
            }
            if ch == b'\\' {
                if *pos >= b.len() {
                    return None;
                }
                let esc = b[*pos];
                *pos += 1;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'b' => out.push('\x08'),
                    b'f' => out.push('\x0c'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'u' => {
                        if *pos + 4 > b.len() {
                            return None;
                        }
                        let hex = std::str::from_utf8(&b[*pos..*pos + 4]).ok()?;
                        let code = u16::from_str_radix(hex, 16).ok()?;
                        *pos += 4;
                        if (0xD800..=0xDBFF).contains(&code) {
                            if *pos + 6 <= b.len() && &b[*pos..*pos + 2] == b"\\u" {
                                let lo_hex = std::str::from_utf8(&b[*pos + 2..*pos + 6]).ok()?;
                                let lo = u16::from_str_radix(lo_hex, 16).ok()?;
                                *pos += 6;
                                if (0xDC00..=0xDFFF).contains(&lo) {
                                    let cp = 0x10000
                                        + (((code as u32 - 0xD800) << 10) | (lo as u32 - 0xDC00));
                                    out.push(char::from_u32(cp)?);
                                    continue;
                                }
                            }
                            return None;
                        }
                        out.push(char::from_u32(code as u32)?);
                    }
                    _ => return None,
                }
            } else {
                // Decode UTF-8 sequence starting at ch
                let start = *pos - 1;
                let rest = std::str::from_utf8(&b[start..]).ok()?;
                let c = rest.chars().next()?;
                out.push(c);
                *pos = start + c.len_utf8();
            }
        }
        None
    }

    skip_ws(bytes, &mut pos);
    if pos >= bytes.len() || bytes[pos] != b'{' {
        return None;
    }
    pos += 1;
    let mut map = HashMap::new();
    skip_ws(bytes, &mut pos);
    if pos < bytes.len() && bytes[pos] == b'}' {
        return Some(map);
    }
    loop {
        skip_ws(bytes, &mut pos);
        let key = parse_str(bytes, &mut pos)?;
        skip_ws(bytes, &mut pos);
        if pos >= bytes.len() || bytes[pos] != b':' {
            return None;
        }
        pos += 1;
        skip_ws(bytes, &mut pos);
        if pos >= bytes.len() {
            return None;
        }
        let val = match bytes[pos] {
            b'"' => JsonVal::Str(parse_str(bytes, &mut pos)?),
            b't' if bytes[pos..].starts_with(b"true") => {
                pos += 4;
                JsonVal::Bool(true)
            }
            b'f' if bytes[pos..].starts_with(b"false") => {
                pos += 5;
                JsonVal::Bool(false)
            }
            b'n' if bytes[pos..].starts_with(b"null") => {
                pos += 4;
                JsonVal::Null
            }
            b'-' | b'0'..=b'9' => {
                let start = pos;
                if bytes[pos] == b'-' {
                    pos += 1;
                }
                while pos < bytes.len() && bytes[pos].is_ascii_digit() {
                    pos += 1;
                }
                let s = std::str::from_utf8(&bytes[start..pos]).ok()?;
                JsonVal::Int(s.parse::<i64>().ok()?)
            }
            _ => return None,
        };
        map.insert(key, val);
        skip_ws(bytes, &mut pos);
        if pos >= bytes.len() {
            return None;
        }
        if bytes[pos] == b',' {
            pos += 1;
            continue;
        }
        if bytes[pos] == b'}' {
            return Some(map);
        }
        return None;
    }
}

/// Formats a `SystemTime` as an RFC 1123 HTTP date (`Mon, 07 Dec 2026 14:30:00 GMT`).
pub fn format_http_date(time: SystemTime) -> String {
    let secs = time
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let days = secs.div_euclid(86400);
    let rem = secs.rem_euclid(86400);
    let hour = rem / 3600;
    let min = (rem % 3600) / 60;
    let sec = rem % 60;

    // Howard Hinnant's civil-from-days algorithm (UTC Gregorian calendar).
    let z = days + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = (z - era * 146097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if month <= 2 { y + 1 } else { y };
    let dow = (days + 4).rem_euclid(7) as usize;

    const DAYS: [&str; 7] = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
    const MONTHS: [&str; 12] = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ];
    format!(
        "{}, {:02} {} {:04} {:02}:{:02}:{:02} GMT",
        DAYS[dow],
        day,
        MONTHS[(month - 1) as usize],
        year,
        hour,
        min,
        sec
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;
    use std::time::Duration;

    #[test]
    fn http_date_formats_epoch_and_known_date() {
        assert_eq!(format_http_date(UNIX_EPOCH), "Thu, 01 Jan 1970 00:00:00 GMT");
        let t = UNIX_EPOCH + Duration::from_secs(1_700_000_000);
        assert_eq!(format_http_date(t), "Tue, 14 Nov 2023 22:13:20 GMT");
    }

    #[test]
    fn byte_range_parsing_handles_standard_suffix_and_invalid() {
        assert_eq!(parse_byte_range(Some("bytes=0-99"), 1000), Ok(Some((0, 99))));
        assert_eq!(
            parse_byte_range(Some("bytes=500-"), 1000),
            Ok(Some((500, 999)))
        );
        assert_eq!(
            parse_byte_range(Some("bytes=900-5000"), 1000),
            Ok(Some((900, 999)))
        );
        assert_eq!(
            parse_byte_range(Some("bytes=-100"), 1000),
            Ok(Some((900, 999)))
        );
        assert_eq!(parse_byte_range(Some("bytes=1000-1005"), 1000), Err(()));
        assert_eq!(parse_byte_range(Some("bytes=50-10"), 1000), Err(()));
        assert_eq!(parse_byte_range(None, 1000), Ok(None));
        // 64-bit offsets past 2 GiB and 4 GiB must parse without 32-bit truncation.
        assert_eq!(
            parse_byte_range(Some("bytes=4294967296-4299161599"), 5_368_709_120),
            Ok(Some((4_294_967_296, 4_299_161_599)))
        );
    }

    #[test]
    fn flat_json_parser_handles_unicode_escapes_and_numbers() {
        let obj = parse_flat_json_object(
            r#"{"path":"/Docs/caf\u00e9 \uD83D\uDE80.txt","size":5368709120,"overwrite":true,"sha256":null}"#,
        )
        .unwrap();
        assert_eq!(
            obj.get("path"),
            Some(&JsonVal::Str("/Docs/café 🚀.txt".to_string()))
        );
        assert_eq!(obj.get("size"), Some(&JsonVal::Int(5_368_709_120)));
        assert_eq!(obj.get("overwrite"), Some(&JsonVal::Bool(true)));
        assert_eq!(obj.get("sha256"), Some(&JsonVal::Null));
    }

    #[test]
    fn chunked_body_reader_reassembles_chunks() {
        let raw = b"PUT /test.txt HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n";
        let mut reader = BufReader::new(Cursor::new(raw.as_slice()));
        let head = read_request_head(&mut reader).unwrap().unwrap();
        assert_eq!(head.method, "PUT");
        assert!(head.is_chunked());
        let body = read_small_body(&mut reader, &head).unwrap();
        assert_eq!(body, b"hello world");
    }
}
