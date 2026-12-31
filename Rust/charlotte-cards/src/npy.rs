// Charlotte for macOS — Animated Name Card Renderer
// Copyright (C) 2026 Charlotte for macOS contributors
// Derived from The-Steambird/charlotte (GPL-3.0-only)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, version 3 of the License.

//! Pure-Rust NumPy `.npy` (v1/v2/v3) and `.npz` archive reader.

use std::fs::File;
use std::io::Read;
use std::path::Path;

use zip::ZipArchive;

use crate::{CardError, Result};

/// Maximum uncompressed `.npy` payload accepted from a `.npz` archive (128 MiB).
pub const MAX_NPY_BYTES: u64 = 128 * 1024 * 1024;

/// Initial buffer capacity cap before reading an untrusted ZIP entry (4 MiB).
const INITIAL_READ_CAP: u64 = 4 * 1024 * 1024;

const NPY_MAGIC: &[u8; 6] = b"\x93NUMPY";

#[derive(Debug, Clone, PartialEq)]
pub enum NpyData {
    U8(Vec<u8>),
    F32(Vec<f32>),
    F64(Vec<f64>),
}

#[derive(Debug, Clone, PartialEq)]
pub struct NpyArray {
    pub shape: Vec<usize>,
    pub data: NpyData,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DType {
    U8,
    F32Le,
    F32Be,
    F64Le,
    F64Be,
}

impl DType {
    fn from_descr(descr: &str) -> Result<Self> {
        match descr {
            "|u1" | "<u1" | ">u1" | "u1" | "uint8" => Ok(Self::U8),
            "<f4" | "=f4" => Ok(Self::F32Le),
            ">f4" => Ok(Self::F32Be),
            "<f8" | "=f8" => Ok(Self::F64Le),
            ">f8" => Ok(Self::F64Be),
            other => Err(CardError::Parse(format!(
                "unsupported .npy dtype descriptor: {other}"
            ))),
        }
    }

    fn item_size(self) -> usize {
        match self {
            Self::U8 => 1,
            Self::F32Le | Self::F32Be => 4,
            Self::F64Le | Self::F64Be => 8,
        }
    }
}

struct NpyHeader {
    dtype: DType,
    fortran_order: bool,
    shape: Vec<usize>,
}

/// Parses a NumPy `.npy` buffer (versions 1.0, 2.0, 3.0) into a C-contiguous `NpyArray`.
pub fn parse_npy(bytes: &[u8]) -> Result<NpyArray> {
    if bytes.len() < 10 || &bytes[..6] != NPY_MAGIC {
        return Err(CardError::Parse("invalid .npy magic header".into()));
    }

    let major = bytes[6];
    let minor = bytes[7];
    let (header_start, header_len) = match major {
        1 => {
            let len = u16::from_le_bytes([bytes[8], bytes[9]]) as usize;
            (10usize, len)
        }
        2 | 3 => {
            if bytes.len() < 12 {
                return Err(CardError::Parse("truncated .npy v2/v3 header".into()));
            }
            let len = u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]) as usize;
            (12usize, len)
        }
        _ => {
            return Err(CardError::Parse(format!(
                "unsupported .npy format version {major}.{minor}"
            )));
        }
    };

    let data_start = header_start
        .checked_add(header_len)
        .ok_or_else(|| CardError::Parse("overflow in .npy header length".into()))?;
    if data_start > bytes.len() {
        return Err(CardError::Parse("truncated .npy header dictionary".into()));
    }

    let header_bytes = &bytes[header_start..data_start];
    let header_str = if major == 3 {
        std::str::from_utf8(header_bytes)
            .map_err(|e| CardError::Parse(format!("invalid UTF-8 in .npy v3 header: {e}")))?
            .to_owned()
    } else {
        // v1/v2 headers are Latin-1 encoded Python dict literals.
        header_bytes.iter().map(|&b| b as char).collect()
    };

    let header = parse_header_dict(&header_str)?;
    let total_elems = header
        .shape
        .iter()
        .try_fold(1usize, |acc, &dim| acc.checked_mul(dim))
        .ok_or_else(|| CardError::Parse("overflow in .npy element count".into()))?;
    let expected_bytes = total_elems
        .checked_mul(header.dtype.item_size())
        .ok_or_else(|| CardError::Parse("overflow in .npy byte size".into()))?;

    let payload = &bytes[data_start..];
    if payload.len() != expected_bytes {
        return Err(CardError::Parse(format!(
            ".npy payload length mismatch: expected {expected_bytes} bytes, got {}",
            payload.len()
        )));
    }

    let data = match header.dtype {
        DType::U8 => {
            let values = if header.fortran_order && header.shape.len() > 1 {
                fortran_to_c(payload, &header.shape)
            } else {
                payload.to_vec()
            };
            NpyData::U8(values)
        }
        DType::F32Le | DType::F32Be => {
            let mut raw = Vec::with_capacity(total_elems);
            for &arr in payload.as_chunks::<4>().0 {
                let val = match header.dtype {
                    DType::F32Le => f32::from_le_bytes(arr),
                    DType::F32Be => f32::from_be_bytes(arr),
                    _ => unreachable!(),
                };
                raw.push(val);
            }
            let values = if header.fortran_order && header.shape.len() > 1 {
                fortran_to_c(&raw, &header.shape)
            } else {
                raw
            };
            NpyData::F32(values)
        }
        DType::F64Le | DType::F64Be => {
            let mut raw = Vec::with_capacity(total_elems);
            for &arr in payload.as_chunks::<8>().0 {
                let val = match header.dtype {
                    DType::F64Le => f64::from_le_bytes(arr),
                    DType::F64Be => f64::from_be_bytes(arr),
                    _ => unreachable!(),
                };
                raw.push(val);
            }
            let values = if header.fortran_order && header.shape.len() > 1 {
                fortran_to_c(&raw, &header.shape)
            } else {
                raw
            };
            NpyData::F64(values)
        }
    };

    Ok(NpyArray {
        shape: header.shape,
        data,
    })
}

/// Converts a Fortran-order (column-major) flat array with `shape` into C-order (row-major).
fn fortran_to_c<T: Copy>(src: &[T], shape: &[usize]) -> Vec<T> {
    if src.is_empty() {
        return Vec::new();
    }
    // Fast path for 3D textures (H, W, C).
    if let &[h, w, c] = shape {
        let mut dst = Vec::with_capacity(src.len());
        let hw = h * w;
        for y in 0..h {
            for x in 0..w {
                let base = y + h * x;
                for ch in 0..c {
                    dst.push(src[base + hw * ch]);
                }
            }
        }
        return dst;
    }

    // General N-D Fortran-to-C reorder.
    let ndim = shape.len();
    let mut f_strides = vec![1usize; ndim];
    for axis in 1..ndim {
        f_strides[axis] = f_strides[axis - 1] * shape[axis - 1];
    }
    let mut dst = Vec::with_capacity(src.len());
    let mut coords = vec![0usize; ndim];
    for _ in 0..src.len() {
        let mut f_idx = 0usize;
        for axis in 0..ndim {
            f_idx += coords[axis] * f_strides[axis];
        }
        dst.push(src[f_idx]);
        // Increment multi-index in C order (last axis fastest).
        for axis in (0..ndim).rev() {
            coords[axis] += 1;
            if coords[axis] < shape[axis] {
                break;
            }
            coords[axis] = 0;
        }
    }
    dst
}

/// Loads one RGBA8 mip level from a `.npz` archive.
///
/// Mirrors `cards/textures.py`: `level` is clamped to the last stored mip level,
/// selecting `"pixels.npy"` for level 0 and `"level{n}.npy"` for level `n > 0`.
pub fn read_npz_rgba_mip(path: &Path, level: usize) -> Result<(usize, usize, Vec<[u8; 4]>)> {
    let file = File::open(path).map_err(|e| {
        if e.kind() == std::io::ErrorKind::NotFound {
            CardError::NotFound(format!("texture archive not found: {}", path.display()))
        } else {
            CardError::Io(format!("failed to open {}: {e}", path.display()))
        }
    })?;
    let mut archive = ZipArchive::new(file)
        .map_err(|e| CardError::Parse(format!("invalid .npz zip archive {}: {e}", path.display())))?;

    let npy_count = archive
        .file_names()
        .filter(|name| name.ends_with(".npy"))
        .count();
    if npy_count == 0 {
        return Err(CardError::Parse(format!(
            ".npz archive contains no .npy entries: {}",
            path.display()
        )));
    }

    let last = level.min(npy_count - 1);
    let member_name = if last == 0 {
        "pixels.npy".to_owned()
    } else {
        format!("level{last}.npy")
    };

    let entry = archive.by_name(&member_name).map_err(|e| {
        CardError::Parse(format!(
            "missing '{member_name}' in {}: {e}",
            path.display()
        ))
    })?;
    let initial_cap = entry.size().min(INITIAL_READ_CAP) as usize;
    let mut buf = Vec::with_capacity(initial_cap);
    entry
        .take(MAX_NPY_BYTES + 1)
        .read_to_end(&mut buf)
        .map_err(|e| {
            CardError::Io(format!(
                "failed reading '{member_name}' from {}: {e}",
                path.display()
            ))
        })?;
    if buf.len() as u64 > MAX_NPY_BYTES {
        return Err(CardError::Parse(format!(
            "'{member_name}' in {} exceeds maximum allowed size ({MAX_NPY_BYTES} bytes)",
            path.display()
        )));
    }

    let array = parse_npy(&buf)?;
    let [height, width, channels] = match array.shape.as_slice() {
        &[h, w, c] => [h, w, c],
        other => {
            return Err(CardError::Parse(format!(
                "expected 3D texture array in '{member_name}', got shape {other:?}"
            )));
        }
    };
    if channels != 4 {
        return Err(CardError::Parse(format!(
            "expected RGBA (4 channels) in '{member_name}', got {channels}"
        )));
    }
    if height == 0 || width == 0 {
        return Err(CardError::Parse(format!(
            "empty texture dimensions ({height}x{width}) in '{member_name}'"
        )));
    }
    let NpyData::U8(bytes) = array.data else {
        return Err(CardError::Parse(format!(
            "expected uint8 texture pixels in '{member_name}'"
        )));
    };

    let pixels = bytes.as_chunks::<4>().0.to_vec();
    Ok((height, width, pixels))
}

// --- Minimal parser for NumPy Python dict header literals ---

struct Cursor<'a> {
    src: &'a [u8],
    pos: usize,
}

impl<'a> Cursor<'a> {
    fn new(s: &'a str) -> Self {
        Self {
            src: s.as_bytes(),
            pos: 0,
        }
    }

    fn skip_ws(&mut self) {
        while self.pos < self.src.len() && self.src[self.pos].is_ascii_whitespace() {
            self.pos += 1;
        }
    }

    fn peek(&mut self) -> Option<u8> {
        self.skip_ws();
        self.src.get(self.pos).copied()
    }

    fn expect(&mut self, byte: u8) -> Result<()> {
        self.skip_ws();
        if self.src.get(self.pos) == Some(&byte) {
            self.pos += 1;
            Ok(())
        } else {
            Err(CardError::Parse(format!(
                "expected '{}' in .npy header at byte {}",
                byte as char, self.pos
            )))
        }
    }

    fn parse_string(&mut self) -> Result<String> {
        self.skip_ws();
        let quote = match self.src.get(self.pos).copied() {
            Some(q @ (b'\'' | b'"')) => {
                self.pos += 1;
                q
            }
            _ => {
                return Err(CardError::Parse(format!(
                    "expected string literal in .npy header at byte {}",
                    self.pos
                )));
            }
        };
        let mut out = String::new();
        while self.pos < self.src.len() {
            let b = self.src[self.pos];
            self.pos += 1;
            if b == quote {
                return Ok(out);
            }
            if b == b'\\' && self.pos < self.src.len() {
                let esc = self.src[self.pos];
                self.pos += 1;
                out.push(esc as char);
            } else {
                out.push(b as char);
            }
        }
        Err(CardError::Parse("unterminated string in .npy header".into()))
    }

    fn parse_bool(&mut self) -> Result<bool> {
        self.skip_ws();
        if self.src[self.pos..].starts_with(b"True") {
            self.pos += 4;
            Ok(true)
        } else if self.src[self.pos..].starts_with(b"False") {
            self.pos += 5;
            Ok(false)
        } else {
            Err(CardError::Parse(format!(
                "expected True/False in .npy header at byte {}",
                self.pos
            )))
        }
    }

    fn parse_usize(&mut self) -> Result<usize> {
        self.skip_ws();
        let start = self.pos;
        while self.pos < self.src.len() && self.src[self.pos].is_ascii_digit() {
            self.pos += 1;
        }
        // Python 2 long suffix `L` occasionally appears in legacy .npy files.
        let end = self.pos;
        if self.pos < self.src.len() && matches!(self.src[self.pos], b'L' | b'l') {
            self.pos += 1;
        }
        if start == end {
            return Err(CardError::Parse(format!(
                "expected integer in .npy header at byte {start}"
            )));
        }
        let s = std::str::from_utf8(&self.src[start..end])
            .map_err(|_| CardError::Parse("invalid integer in .npy header".into()))?;
        s.parse::<usize>()
            .map_err(|e| CardError::Parse(format!("invalid shape dimension '{s}': {e}")))
    }

    fn parse_shape(&mut self) -> Result<Vec<usize>> {
        self.expect(b'(')?;
        let mut dims = Vec::new();
        loop {
            if self.peek() == Some(b')') {
                self.pos += 1;
                break;
            }
            dims.push(self.parse_usize()?);
            match self.peek() {
                Some(b',') => {
                    self.pos += 1;
                }
                Some(b')') => {
                    self.pos += 1;
                    break;
                }
                _ => {
                    return Err(CardError::Parse(format!(
                        "unexpected token in .npy shape at byte {}",
                        self.pos
                    )));
                }
            }
        }
        Ok(dims)
    }
}

fn parse_header_dict(header: &str) -> Result<NpyHeader> {
    let mut cur = Cursor::new(header);
    cur.expect(b'{')?;

    let mut descr: Option<String> = None;
    let mut fortran_order: Option<bool> = None;
    let mut shape: Option<Vec<usize>> = None;

    loop {
        if cur.peek() == Some(b'}') {
            break;
        }
        let key = cur.parse_string()?;
        cur.expect(b':')?;
        match key.as_str() {
            "descr" => descr = Some(cur.parse_string()?),
            "fortran_order" => fortran_order = Some(cur.parse_bool()?),
            "shape" => shape = Some(cur.parse_shape()?),
            other => {
                return Err(CardError::Parse(format!(
                    "unexpected key '{other}' in .npy header"
                )));
            }
        }
        match cur.peek() {
            Some(b',') => cur.pos += 1,
            Some(b'}') => {
                break;
            }
            _ => {
                return Err(CardError::Parse(format!(
                    "expected ',' or '}}' in .npy header at byte {}",
                    cur.pos
                )));
            }
        }
    }

    let descr = descr.ok_or_else(|| CardError::Parse("missing 'descr' in .npy header".into()))?;
    let fortran_order = fortran_order
        .ok_or_else(|| CardError::Parse("missing 'fortran_order' in .npy header".into()))?;
    let shape = shape.ok_or_else(|| CardError::Parse("missing 'shape' in .npy header".into()))?;

    Ok(NpyHeader {
        dtype: DType::from_descr(&descr)?,
        fortran_order,
        shape,
    })
}
