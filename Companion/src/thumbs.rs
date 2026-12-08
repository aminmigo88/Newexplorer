//! Thumbnails for the Fast Companion (`GET /_nx/v1/thumb`).
//!
//! On Windows the Companion asks the Shell for the same thumbnail File Explorer shows
//! (`IShellItemImageFactory`, thumbnails only, never generic icons) and sends it as a small
//! baseline JPEG made by the dependency-free encoder below. Other platforms report no thumbnails,
//! so NewExplorer keeps its own file-type icons there.

#![cfg_attr(not(windows), allow(dead_code))]

use std::fmt;
use std::path::Path;

/// Largest and smallest edge NewExplorer may ask for.
pub const MAX_THUMB_PX: u32 = 512;
pub const MIN_THUMB_PX: u32 = 32;
const JPEG_QUALITY: u8 = 82;

#[derive(Debug)]
pub enum ThumbError {
    /// This platform can't make thumbnails.
    #[cfg_attr(windows, allow(dead_code))]
    Unsupported,
    /// Windows has no thumbnail for this file (only an icon), so none is sent.
    NoThumbnail,
    Failed(String),
}

impl fmt::Display for ThumbError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ThumbError::Unsupported => write!(f, "Thumbnails aren't available on this computer."),
            ThumbError::NoThumbnail => write!(f, "No thumbnail for this file."),
            ThumbError::Failed(msg) => write!(f, "{msg}"),
        }
    }
}

/// True where `thumbnail_jpeg` can work, so the Companion advertises the `thumbnail` capability.
pub fn supported() -> bool {
    cfg!(windows)
}

/// Clamp a requested edge length to the supported range.
pub fn clamp_px(requested: Option<u32>) -> u32 {
    requested.unwrap_or(128).clamp(MIN_THUMB_PX, MAX_THUMB_PX)
}

/// A JPEG thumbnail of `path` that fits in `px` × `px`.
pub fn thumbnail_jpeg(path: &Path, px: u32) -> Result<Vec<u8>, ThumbError> {
    #[cfg(windows)]
    {
        let (width, height, rgb) = win::shell_thumbnail_rgb(path, px)?;
        Ok(encode_jpeg(&rgb, width, height, JPEG_QUALITY))
    }
    #[cfg(not(windows))]
    {
        let _ = (path, px, JPEG_QUALITY);
        Err(ThumbError::Unsupported)
    }
}

// MARK: - Baseline JPEG encoder (4:4:4, standard Annex K tables)

const ZIGZAG: [usize; 64] = [
    0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20,
    13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59,
    52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
];

const STD_LUMA_QT: [u8; 64] = [
    16, 11, 10, 16, 24, 40, 51, 61, 12, 12, 14, 19, 26, 58, 60, 55, 14, 13, 16, 24, 40, 57, 69, 56,
    14, 17, 22, 29, 51, 87, 80, 62, 18, 22, 37, 56, 68, 109, 103, 77, 24, 35, 55, 64, 81, 104, 113,
    92, 49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99,
];

const STD_CHROMA_QT: [u8; 64] = [
    17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99, 24, 26, 56, 99, 99, 99, 99, 99,
    47, 66, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
];

const DC_LUMA_BITS: [u8; 16] = [0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0];
const DC_CHROMA_BITS: [u8; 16] = [0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0];
const DC_VALUES: [u8; 12] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];

const AC_LUMA_BITS: [u8; 16] = [0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d];
const AC_LUMA_VALUES: [u8; 162] = [
    0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06, 0x13, 0x51, 0x61, 0x07,
    0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08, 0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0,
    0x24, 0x33, 0x62, 0x72, 0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
    0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49,
    0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69,
    0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
    0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7,
    0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5,
    0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
    0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
    0xf9, 0xfa,
];

const AC_CHROMA_BITS: [u8; 16] = [0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77];
const AC_CHROMA_VALUES: [u8; 162] = [
    0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41, 0x51, 0x07, 0x61, 0x71,
    0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91, 0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0,
    0x15, 0x62, 0x72, 0xd1, 0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26,
    0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48,
    0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68,
    0x69, 0x6a, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
    0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3, 0xa4, 0xa5,
    0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3,
    0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
    0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8,
    0xf9, 0xfa,
];

/// (code, length) for each symbol, built from a JPEG BITS/HUFFVAL table (Annex C).
struct HuffTable {
    codes: [(u16, u8); 256],
}

impl HuffTable {
    fn new(bits: &[u8; 16], values: &[u8]) -> Self {
        let mut codes = [(0u16, 0u8); 256];
        let mut code: u16 = 0;
        let mut k = 0usize;
        for (len_idx, count) in bits.iter().enumerate() {
            for _ in 0..*count {
                codes[values[k] as usize] = (code, (len_idx + 1) as u8);
                code += 1;
                k += 1;
            }
            code <<= 1;
        }
        Self { codes }
    }
}

struct BitWriter {
    out: Vec<u8>,
    acc: u32,
    count: u8,
}

impl BitWriter {
    fn put(&mut self, code: u16, len: u8) {
        for i in (0..len).rev() {
            let bit = ((code >> i) & 1) as u32;
            self.acc = (self.acc << 1) | bit;
            self.count += 1;
            if self.count == 8 {
                let byte = self.acc as u8;
                self.out.push(byte);
                if byte == 0xFF {
                    self.out.push(0x00);
                }
                self.acc = 0;
                self.count = 0;
            }
        }
    }

    fn flush(&mut self) {
        while self.count != 0 {
            self.put(1, 1);
        }
    }
}

fn scaled_table(base: &[u8; 64], quality: u8) -> [u8; 64] {
    let q = quality.clamp(1, 100) as u32;
    let scale = if q < 50 { 5000 / q } else { 200 - 2 * q };
    let mut out = [0u8; 64];
    for (i, v) in base.iter().enumerate() {
        out[i] = ((*v as u32 * scale + 50) / 100).clamp(1, 255) as u8;
    }
    out
}

fn magnitude_category(v: i32) -> (u8, u16) {
    if v == 0 {
        return (0, 0);
    }
    let abs = v.unsigned_abs();
    let cat = (32 - abs.leading_zeros()) as u8;
    let bits = if v > 0 { v as u32 } else { (v + (1 << cat) - 1) as u32 };
    (cat, (bits & ((1u32 << cat) - 1)) as u16)
}

fn segment(out: &mut Vec<u8>, marker: u8, payload: &[u8]) {
    out.push(0xFF);
    out.push(marker);
    let len = (payload.len() + 2) as u16;
    out.extend_from_slice(&len.to_be_bytes());
    out.extend_from_slice(payload);
}

/// Encode RGB pixels (row-major, 3 bytes per pixel) as a baseline JPEG.
pub fn encode_jpeg(rgb: &[u8], width: u32, height: u32, quality: u8) -> Vec<u8> {
    let w = width.max(1) as usize;
    let h = height.max(1) as usize;
    assert!(rgb.len() >= w * h * 3, "pixel buffer too small");

    let luma_qt = scaled_table(&STD_LUMA_QT, quality);
    let chroma_qt = scaled_table(&STD_CHROMA_QT, quality);

    let mut out = Vec::with_capacity(w * h / 2 + 1024);
    out.extend_from_slice(&[0xFF, 0xD8]);
    // JFIF APP0 so every decoder treats the three components as YCbCr.
    segment(&mut out, 0xE0, b"JFIF\0\x01\x01\x00\x00\x01\x00\x01\x00\x00");
    let mut dqt = Vec::with_capacity(130);
    for (id, table) in [(0u8, &luma_qt), (1u8, &chroma_qt)] {
        dqt.push(id);
        for &z in ZIGZAG.iter() {
            dqt.push(table[z]);
        }
    }
    segment(&mut out, 0xDB, &dqt);
    let mut sof = vec![8u8];
    sof.extend_from_slice(&(h as u16).to_be_bytes());
    sof.extend_from_slice(&(w as u16).to_be_bytes());
    sof.extend_from_slice(&[3, 1, 0x11, 0, 2, 0x11, 1, 3, 0x11, 1]);
    segment(&mut out, 0xC0, &sof);
    let mut dht = Vec::new();
    for (class_id, bits, values) in [
        (0x00u8, &DC_LUMA_BITS, &DC_VALUES[..]),
        (0x10u8, &AC_LUMA_BITS, &AC_LUMA_VALUES[..]),
        (0x01u8, &DC_CHROMA_BITS, &DC_VALUES[..]),
        (0x11u8, &AC_CHROMA_BITS, &AC_CHROMA_VALUES[..]),
    ] {
        dht.push(class_id);
        dht.extend_from_slice(bits);
        dht.extend_from_slice(values);
    }
    segment(&mut out, 0xC4, &dht);
    segment(&mut out, 0xDA, &[3, 1, 0x00, 2, 0x11, 3, 0x11, 0, 63, 0]);

    let dc_luma = HuffTable::new(&DC_LUMA_BITS, &DC_VALUES);
    let ac_luma = HuffTable::new(&AC_LUMA_BITS, &AC_LUMA_VALUES);
    let dc_chroma = HuffTable::new(&DC_CHROMA_BITS, &DC_VALUES);
    let ac_chroma = HuffTable::new(&AC_CHROMA_BITS, &AC_CHROMA_VALUES);

    // cos((2x+1)uπ/16) for the separable forward DCT.
    let mut cos_table = [[0f32; 8]; 8];
    for (x, row) in cos_table.iter_mut().enumerate() {
        for (u, cell) in row.iter_mut().enumerate() {
            *cell = (((2 * x + 1) as f32) * (u as f32) * std::f32::consts::PI / 16.0).cos();
        }
    }

    let mut writer = BitWriter {
        out,
        acc: 0,
        count: 0,
    };
    let mut prev_dc = [0i32; 3];
    let mut block = [[0f32; 64]; 3];

    for by in (0..h).step_by(8) {
        for bx in (0..w).step_by(8) {
            for y in 0..8 {
                let sy = (by + y).min(h - 1);
                for x in 0..8 {
                    let sx = (bx + x).min(w - 1);
                    let i = (sy * w + sx) * 3;
                    let (r, g, b) = (rgb[i] as f32, rgb[i + 1] as f32, rgb[i + 2] as f32);
                    block[0][y * 8 + x] = 0.299 * r + 0.587 * g + 0.114 * b - 128.0;
                    block[1][y * 8 + x] = -0.168_736 * r - 0.331_264 * g + 0.5 * b;
                    block[2][y * 8 + x] = 0.5 * r - 0.418_688 * g - 0.081_312 * b;
                }
            }
            for comp in 0..3 {
                let (qt, dc, ac) = if comp == 0 {
                    (&luma_qt, &dc_luma, &ac_luma)
                } else {
                    (&chroma_qt, &dc_chroma, &ac_chroma)
                };
                let coeffs = forward_dct(&block[comp], &cos_table);
                let mut zz = [0i32; 64];
                for k in 0..64 {
                    let natural = ZIGZAG[k];
                    zz[k] = (coeffs[natural] / qt[natural] as f32).round() as i32;
                }
                let diff = zz[0] - prev_dc[comp];
                prev_dc[comp] = zz[0];
                let (cat, bits) = magnitude_category(diff);
                let (code, len) = dc.codes[cat as usize];
                writer.put(code, len);
                if cat > 0 {
                    writer.put(bits, cat);
                }
                let mut run = 0u8;
                for &value in zz.iter().skip(1) {
                    if value == 0 {
                        run += 1;
                        continue;
                    }
                    while run >= 16 {
                        let (code, len) = ac.codes[0xF0];
                        writer.put(code, len);
                        run -= 16;
                    }
                    let (cat, bits) = magnitude_category(value);
                    let symbol = (run << 4) | cat;
                    let (code, len) = ac.codes[symbol as usize];
                    writer.put(code, len);
                    writer.put(bits, cat);
                    run = 0;
                }
                if run > 0 {
                    let (code, len) = ac.codes[0x00];
                    writer.put(code, len);
                }
            }
        }
    }
    writer.flush();
    let mut out = writer.out;
    out.extend_from_slice(&[0xFF, 0xD9]);
    out
}

fn forward_dct(input: &[f32; 64], cos_table: &[[f32; 8]; 8]) -> [f32; 64] {
    let c = |k: usize| if k == 0 { std::f32::consts::FRAC_1_SQRT_2 } else { 1.0 };
    let mut tmp = [0f32; 64];
    for y in 0..8 {
        for u in 0..8 {
            let mut sum = 0f32;
            for x in 0..8 {
                sum += input[y * 8 + x] * cos_table[x][u];
            }
            tmp[y * 8 + u] = sum * c(u) / 2.0;
        }
    }
    let mut out = [0f32; 64];
    for u in 0..8 {
        for v in 0..8 {
            let mut sum = 0f32;
            for y in 0..8 {
                sum += tmp[y * 8 + u] * cos_table[y][v];
            }
            out[v * 8 + u] = sum * c(v) / 2.0;
        }
    }
    out
}

/// Flatten premultiplied BGRA (as Windows bitmaps hold it) onto white, returning RGB.
/// Bitmaps whose alpha is zero everywhere carry no transparency and are copied as they are.
pub fn bgra_premultiplied_to_rgb(bgra: &[u8], width: u32, height: u32) -> Vec<u8> {
    let count = (width as usize) * (height as usize);
    let opaque = bgra.chunks_exact(4).take(count).all(|p| p[3] == 0);
    let mut rgb = Vec::with_capacity(count * 3);
    for p in bgra.chunks_exact(4).take(count) {
        let (b, g, r, a) = (p[0] as u32, p[1] as u32, p[2] as u32, p[3] as u32);
        if opaque || a == 255 {
            rgb.extend_from_slice(&[r as u8, g as u8, b as u8]);
        } else {
            let white = 255 - a;
            rgb.push((r + white).min(255) as u8);
            rgb.push((g + white).min(255) as u8);
            rgb.push((b + white).min(255) as u8);
        }
    }
    rgb
}

/// Box-filter downscale of RGB pixels so the longer edge is at most `max_edge`.
pub fn downscale_rgb(rgb: &[u8], width: u32, height: u32, max_edge: u32) -> (u32, u32, Vec<u8>) {
    let longest = width.max(height);
    if longest <= max_edge || width == 0 || height == 0 {
        return (width, height, rgb.to_vec());
    }
    let nw = ((width as u64 * max_edge as u64) / longest as u64).max(1) as u32;
    let nh = ((height as u64 * max_edge as u64) / longest as u64).max(1) as u32;
    let mut out = vec![0u8; (nw * nh * 3) as usize];
    for y in 0..nh {
        let y0 = (y as u64 * height as u64 / nh as u64) as u32;
        let y1 = (((y + 1) as u64 * height as u64 / nh as u64) as u32).max(y0 + 1);
        for x in 0..nw {
            let x0 = (x as u64 * width as u64 / nw as u64) as u32;
            let x1 = (((x + 1) as u64 * width as u64 / nw as u64) as u32).max(x0 + 1);
            let mut sum = [0u64; 3];
            let mut n = 0u64;
            for sy in y0..y1.min(height) {
                for sx in x0..x1.min(width) {
                    let i = ((sy * width + sx) * 3) as usize;
                    sum[0] += rgb[i] as u64;
                    sum[1] += rgb[i + 1] as u64;
                    sum[2] += rgb[i + 2] as u64;
                    n += 1;
                }
            }
            let o = ((y * nw + x) * 3) as usize;
            for c in 0..3 {
                out[o + c] = (sum[c] / n.max(1)) as u8;
            }
        }
    }
    (nw, nh, out)
}

// MARK: - Windows Shell thumbnails (IShellItemImageFactory via raw COM FFI, zero crates)

#[cfg(windows)]
mod win {
    use super::{bgra_premultiplied_to_rgb, downscale_rgb, ThumbError};
    use std::ffi::{c_void, OsStr};
    use std::os::windows::ffi::OsStrExt;
    use std::path::Path;
    use std::ptr;

    type HResult = i32;
    type Hbitmap = isize;
    type Hdc = isize;

    #[repr(C)]
    #[allow(dead_code)]
    struct Guid {
        data1: u32,
        data2: u16,
        data3: u16,
        data4: [u8; 8],
    }

    // {bcc18b79-ba16-442f-80c4-8a59c30c463b}
    const IID_ISHELLITEMIMAGEFACTORY: Guid = Guid {
        data1: 0xbcc1_8b79,
        data2: 0xba16,
        data3: 0x442f,
        data4: [0x80, 0xc4, 0x8a, 0x59, 0xc3, 0x0c, 0x46, 0x3b],
    };

    #[repr(C)]
    #[derive(Clone, Copy)]
    #[allow(dead_code)]
    struct SizeW {
        cx: i32,
        cy: i32,
    }

    #[repr(C)]
    #[allow(dead_code)]
    struct ImageFactoryVtbl {
        query_interface: unsafe extern "system" fn(*mut c_void, *const Guid, *mut *mut c_void) -> HResult,
        add_ref: unsafe extern "system" fn(*mut c_void) -> u32,
        release: unsafe extern "system" fn(*mut c_void) -> u32,
        get_image: unsafe extern "system" fn(*mut c_void, SizeW, u32, *mut Hbitmap) -> HResult,
    }

    #[repr(C)]
    #[allow(dead_code)]
    struct ImageFactory {
        vtbl: *const ImageFactoryVtbl,
    }

    #[repr(C)]
    #[allow(dead_code)]
    struct Bitmap {
        bm_type: i32,
        bm_width: i32,
        bm_height: i32,
        bm_width_bytes: i32,
        bm_planes: u16,
        bm_bits_pixel: u16,
        bm_bits: *mut c_void,
    }

    #[repr(C)]
    #[allow(dead_code)]
    struct BitmapInfoHeader {
        bi_size: u32,
        bi_width: i32,
        bi_height: i32,
        bi_planes: u16,
        bi_bit_count: u16,
        bi_compression: u32,
        bi_size_image: u32,
        bi_x_pels_per_meter: i32,
        bi_y_pels_per_meter: i32,
        bi_clr_used: u32,
        bi_clr_important: u32,
    }

    #[repr(C)]
    #[allow(dead_code)]
    struct BitmapInfo {
        header: BitmapInfoHeader,
        colors: [u32; 4],
    }

    const COINIT_APARTMENTTHREADED: u32 = 0x2;
    const COINIT_DISABLE_OLE1DDE: u32 = 0x4;
    const SIIGBF_THUMBNAILONLY: u32 = 0x08;
    const BI_RGB: u32 = 0;
    const DIB_RGB_COLORS: u32 = 0;

    #[link(name = "ole32")]
    extern "system" {
        fn CoInitializeEx(reserved: *mut c_void, coinit: u32) -> HResult;
        fn CoUninitialize();
    }

    #[link(name = "shell32")]
    extern "system" {
        fn SHCreateItemFromParsingName(
            path: *const u16,
            bind_ctx: *mut c_void,
            riid: *const Guid,
            out: *mut *mut c_void,
        ) -> HResult;
    }

    #[link(name = "gdi32")]
    extern "system" {
        fn GetObjectW(handle: Hbitmap, size: i32, out: *mut c_void) -> i32;
        fn GetDIBits(
            hdc: Hdc,
            bitmap: Hbitmap,
            start: u32,
            lines: u32,
            bits: *mut c_void,
            info: *mut BitmapInfo,
            usage: u32,
        ) -> i32;
        fn DeleteObject(handle: Hbitmap) -> i32;
        fn CreateCompatibleDC(hdc: Hdc) -> Hdc;
        fn DeleteDC(hdc: Hdc) -> i32;
    }

    struct ComScope(bool);
    impl Drop for ComScope {
        fn drop(&mut self) {
            if self.0 {
                unsafe { CoUninitialize() };
            }
        }
    }

    /// The path as the Shell parses it: no `\\?\` prefix, UNC paths as `\\server\share`.
    fn shell_path(path: &Path) -> Vec<u16> {
        let raw = path.to_string_lossy();
        let cleaned = if let Some(rest) = raw.strip_prefix(r"\\?\UNC\") {
            format!(r"\\{rest}")
        } else if let Some(rest) = raw.strip_prefix(r"\\?\") {
            rest.to_string()
        } else {
            raw.into_owned()
        };
        OsStr::new(&cleaned).encode_wide().chain(std::iter::once(0)).collect()
    }

    pub fn shell_thumbnail_rgb(path: &Path, px: u32) -> Result<(u32, u32, Vec<u8>), ThumbError> {
        let init = unsafe { CoInitializeEx(ptr::null_mut(), COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE) };
        // S_OK and S_FALSE both need a matching CoUninitialize; a thread already in another
        // apartment (RPC_E_CHANGED_MODE) can still use COM without one.
        let _scope = ComScope(init == 0 || init == 1);

        let wide = shell_path(path);
        let mut factory: *mut c_void = ptr::null_mut();
        let hr = unsafe {
            SHCreateItemFromParsingName(wide.as_ptr(), ptr::null_mut(), &IID_ISHELLITEMIMAGEFACTORY, &mut factory)
        };
        if hr < 0 || factory.is_null() {
            return Err(ThumbError::Failed(format!("The Shell can't open this file (0x{:08x}).", hr as u32)));
        }
        let object = factory as *mut ImageFactory;
        let mut bitmap: Hbitmap = 0;
        let size = SizeW { cx: px as i32, cy: px as i32 };
        let hr = unsafe { ((*(*object).vtbl).get_image)(factory, size, SIIGBF_THUMBNAILONLY, &mut bitmap) };
        unsafe { ((*(*object).vtbl).release)(factory) };
        if hr < 0 || bitmap == 0 {
            return Err(ThumbError::NoThumbnail);
        }

        let result = unsafe { read_bitmap(bitmap) };
        unsafe { DeleteObject(bitmap) };
        let (width, height, bgra) = result?;
        let rgb = bgra_premultiplied_to_rgb(&bgra, width, height);
        Ok(downscale_rgb(&rgb, width, height, px))
    }

    unsafe fn read_bitmap(bitmap: Hbitmap) -> Result<(u32, u32, Vec<u8>), ThumbError> {
        let mut info: Bitmap = std::mem::zeroed();
        if GetObjectW(bitmap, std::mem::size_of::<Bitmap>() as i32, &mut info as *mut Bitmap as *mut c_void) == 0 {
            return Err(ThumbError::Failed("The thumbnail bitmap can't be read.".to_string()));
        }
        let width = info.bm_width.unsigned_abs();
        let height = info.bm_height.unsigned_abs();
        if width == 0 || height == 0 || width > 4096 || height > 4096 {
            return Err(ThumbError::NoThumbnail);
        }
        let mut header: BitmapInfo = std::mem::zeroed();
        header.header.bi_size = std::mem::size_of::<BitmapInfoHeader>() as u32;
        header.header.bi_width = width as i32;
        header.header.bi_height = -(height as i32); // top-down rows
        header.header.bi_planes = 1;
        header.header.bi_bit_count = 32;
        header.header.bi_compression = BI_RGB;
        let mut pixels = vec![0u8; (width * height * 4) as usize];
        let dc = CreateCompatibleDC(0);
        let lines = GetDIBits(
            dc,
            bitmap,
            0,
            height,
            pixels.as_mut_ptr() as *mut c_void,
            &mut header,
            DIB_RGB_COLORS,
        );
        if dc != 0 {
            DeleteDC(dc);
        }
        if lines <= 0 {
            return Err(ThumbError::Failed("The thumbnail pixels can't be read.".to_string()));
        }
        Ok((width, height, pixels))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn gradient(width: u32, height: u32) -> Vec<u8> {
        let mut rgb = Vec::with_capacity((width * height * 3) as usize);
        for y in 0..height {
            for x in 0..width {
                rgb.push((x * 255 / width.max(1)) as u8);
                rgb.push((y * 255 / height.max(1)) as u8);
                rgb.push(((x + y) * 127 / (width + height).max(1)) as u8);
            }
        }
        rgb
    }

    #[test]
    fn jpeg_encoder_writes_complete_baseline_stream() {
        for (w, h) in [(1u32, 1u32), (8, 8), (13, 7), (128, 96)] {
            let jpeg = encode_jpeg(&gradient(w, h), w, h, 82);
            assert_eq!(&jpeg[..2], &[0xFF, 0xD8], "SOI");
            assert_eq!(&jpeg[jpeg.len() - 2..], &[0xFF, 0xD9], "EOI");
            // Walk the marker segments up to the scan.
            let mut i = 2usize;
            let mut seen = Vec::new();
            loop {
                assert_eq!(jpeg[i], 0xFF);
                let marker = jpeg[i + 1];
                let len = u16::from_be_bytes([jpeg[i + 2], jpeg[i + 3]]) as usize;
                seen.push(marker);
                if marker == 0xC0 {
                    assert_eq!(u16::from_be_bytes([jpeg[i + 5], jpeg[i + 6]]) as u32, h);
                    assert_eq!(u16::from_be_bytes([jpeg[i + 7], jpeg[i + 8]]) as u32, w);
                }
                i += 2 + len;
                if marker == 0xDA {
                    break;
                }
            }
            assert_eq!(seen, vec![0xE0, 0xDB, 0xC0, 0xC4, 0xDA]);
            // Entropy-coded data never contains an unstuffed 0xFF before EOI.
            let scan = &jpeg[i..jpeg.len() - 2];
            for pair in scan.windows(2) {
                if pair[0] == 0xFF {
                    assert_eq!(pair[1], 0x00);
                }
            }
        }
    }

    #[test]
    fn huffman_tables_are_prefix_free_and_complete() {
        for (bits, values) in [
            (&DC_LUMA_BITS, &DC_VALUES[..]),
            (&DC_CHROMA_BITS, &DC_VALUES[..]),
            (&AC_LUMA_BITS, &AC_LUMA_VALUES[..]),
            (&AC_CHROMA_BITS, &AC_CHROMA_VALUES[..]),
        ] {
            assert_eq!(bits.iter().map(|b| *b as usize).sum::<usize>(), values.len());
            let table = HuffTable::new(bits, values);
            let codes: Vec<(u16, u8)> = values.iter().map(|v| table.codes[*v as usize]).collect();
            for (i, a) in codes.iter().enumerate() {
                for (j, b) in codes.iter().enumerate() {
                    if i == j || a.1 > b.1 {
                        continue;
                    }
                    assert_ne!(b.0 >> (b.1 - a.1), a.0, "code {i} is a prefix of {j}");
                }
            }
        }
    }

    #[test]
    fn magnitude_categories_match_jpeg_rules() {
        assert_eq!(magnitude_category(0), (0, 0));
        assert_eq!(magnitude_category(1), (1, 1));
        assert_eq!(magnitude_category(-1), (1, 0));
        assert_eq!(magnitude_category(3), (2, 3));
        assert_eq!(magnitude_category(-3), (2, 0));
        assert_eq!(magnitude_category(-2), (2, 1));
        assert_eq!(magnitude_category(255), (8, 255));
        assert_eq!(magnitude_category(-255), (8, 0));
    }

    #[test]
    fn alpha_flattening_and_downscale_work() {
        // Opaque bitmap with zero alpha everywhere is copied as is (BGRA -> RGB).
        let opaque = [10u8, 20, 30, 0, 40, 50, 60, 0];
        assert_eq!(bgra_premultiplied_to_rgb(&opaque, 2, 1), vec![30, 20, 10, 60, 50, 40]);
        // Half-transparent premultiplied red over white becomes pink.
        let half = [0u8, 0, 128, 128, 0, 0, 0, 255];
        assert_eq!(bgra_premultiplied_to_rgb(&half, 2, 1), vec![255, 127, 127, 0, 0, 0]);
        let (w, h, px) = downscale_rgb(&gradient(400, 200), 400, 200, 128);
        assert_eq!((w, h), (128, 64));
        assert_eq!(px.len(), 128 * 64 * 3);
        assert_eq!(clamp_px(Some(4)), MIN_THUMB_PX);
        assert_eq!(clamp_px(Some(9000)), MAX_THUMB_PX);
        assert_eq!(clamp_px(None), 128);
        assert_eq!(supported(), cfg!(windows));
    }
}
