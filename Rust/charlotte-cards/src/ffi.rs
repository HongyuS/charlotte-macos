// Charlotte for macOS — Animated Name Card Renderer
// Copyright (C) 2026 Charlotte for macOS contributors
// Derived from The-Steambird/charlotte (GPL-3.0-only)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, version 3 of the License.

//! Panic-safe C-ABI boundary matching `include/charlotte_cards.h`.

use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::Path;
use std::ptr;

use crate::CardError;
use crate::card::Card;

pub const CHARLOTTE_CARD_SOUND_FILE_MAX: usize = 256;

#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CharlotteCardStatus {
    Ok = 0,
    ErrNullPointer = 1,
    ErrInvalidUtf8 = 2,
    ErrInvalidArgument = 3,
    ErrNotFound = 4,
    ErrIo = 5,
    ErrParse = 6,
    ErrFrameOutOfRange = 7,
    ErrBufferTooSmall = 8,
    ErrRender = 9,
    ErrInternalPanic = 10,
}

impl From<&CardError> for CharlotteCardStatus {
    fn from(err: &CardError) -> Self {
        match err {
            CardError::InvalidArgument(_) => Self::ErrInvalidArgument,
            CardError::NotFound(_) => Self::ErrNotFound,
            CardError::Io(_) => Self::ErrIo,
            CardError::Parse(_) => Self::ErrParse,
            CardError::FrameOutOfRange(_) => Self::ErrFrameOutOfRange,
            CardError::BufferTooSmall(_) => Self::ErrBufferTooSmall,
            CardError::Render(_) => Self::ErrRender,
        }
    }
}

#[repr(C)]
pub struct CharlotteCardInfo {
    pub first_frame: u32,
    pub last_frame: u32,
    pub frame_count: u32,
    pub width: u32,
    pub height: u32,
    pub has_sound: bool,
    pub sound_start_seconds: f64,
    pub sound_gain: f64,
    pub sound_file: [c_char; CHARLOTTE_CARD_SOUND_FILE_MAX],
}

/// Opaque C handle owning a loaded `Card` plus its configured language and dimensions.
pub struct CharlotteCardContext {
    card: Card,
    language: String,
    width: usize,
    height: usize,
}

/// Validates `width * height * channels * size_of::<f32>() <= isize::MAX` so slice creation
/// across FFI can never violate `slice::from_raw_parts(_mut)` byte-length preconditions.
fn checked_frame_f32_len(width: usize, height: usize, channels: usize) -> Option<usize> {
    let elems = width.checked_mul(height)?.checked_mul(channels)?;
    let bytes = elems.checked_mul(std::mem::size_of::<f32>())?;
    (bytes <= isize::MAX as usize).then_some(elems)
}

/// Returns true if two `f32` slices of `elem_count` elements overlap in memory.
fn ranges_overlap(a: *const f32, b: *const f32, elem_count: usize) -> bool {
    let byte_len = elem_count.saturating_mul(std::mem::size_of::<f32>());
    let a_start = a as usize;
    let b_start = b as usize;
    let a_end = a_start.saturating_add(byte_len);
    let b_end = b_start.saturating_add(byte_len);
    a_start < b_end && b_start < a_end
}

/// Writes a NUL-terminated UTF-8 message into `err_buf`, respecting UTF-8 char boundaries.
unsafe fn write_err_buf(err_buf: *mut c_char, err_buf_len: usize, msg: &str) {
    if err_buf.is_null() || err_buf_len == 0 {
        return;
    }
    let max_bytes = (err_buf_len - 1).min(isize::MAX as usize - 1);
    let mut copy_len = msg.len().min(max_bytes);
    while copy_len > 0 && !msg.is_char_boundary(copy_len) {
        copy_len -= 1;
    }
    // SAFETY: Caller guarantees `err_buf` is valid for `err_buf_len >= copy_len + 1` bytes.
    unsafe {
        let dst = std::slice::from_raw_parts_mut(err_buf as *mut u8, copy_len + 1);
        let src = &msg.as_bytes()[..copy_len];
        for (d, &s) in dst[..copy_len].iter_mut().zip(src) {
            *d = if s == 0 { b' ' } else { s };
        }
        dst[copy_len] = 0;
    }
}

unsafe fn cstr_to_str<'a>(ptr: *const c_char, name: &str) -> Result<&'a str, (CharlotteCardStatus, String)> {
    if ptr.is_null() {
        return Err((
            CharlotteCardStatus::ErrNullPointer,
            format!("null pointer argument '{name}'"),
        ));
    }
    // SAFETY: Caller guarantees NUL-terminated string when non-NULL.
    unsafe { CStr::from_ptr(ptr) }.to_str().map_err(|e| {
        (
            CharlotteCardStatus::ErrInvalidUtf8,
            format!("invalid UTF-8 in '{name}': {e}"),
        )
    })
}

/// Takes a raw `u32` (matching C `enum CharlotteCardStatus` underlying ABI on arm64-apple-darwin)
/// so an out-of-range discriminant passed from C never triggers Rust enum-validity UB.
#[unsafe(no_mangle)]
pub extern "C" fn charlotte_card_status_message(status: u32) -> *const c_char {
    let msg: &'static CStr = match status {
        x if x == CharlotteCardStatus::Ok as u32 => c"ok",
        x if x == CharlotteCardStatus::ErrNullPointer as u32 => c"null pointer argument",
        x if x == CharlotteCardStatus::ErrInvalidUtf8 as u32 => c"invalid UTF-8 string argument",
        x if x == CharlotteCardStatus::ErrInvalidArgument as u32 => c"invalid argument",
        x if x == CharlotteCardStatus::ErrNotFound as u32 => c"card or texture asset not found",
        x if x == CharlotteCardStatus::ErrIo as u32 => c"I/O error reading card asset",
        x if x == CharlotteCardStatus::ErrParse as u32 => {
            c"failed to parse card display list or texture"
        }
        x if x == CharlotteCardStatus::ErrFrameOutOfRange as u32 => c"frame index out of range",
        x if x == CharlotteCardStatus::ErrBufferTooSmall as u32 => c"output buffer too small",
        x if x == CharlotteCardStatus::ErrRender as u32 => c"card rendering error",
        x if x == CharlotteCardStatus::ErrInternalPanic as u32 => {
            c"internal panic caught across FFI boundary"
        }
        _ => c"unknown status",
    };
    msg.as_ptr()
}

/// Opens a name card display list and returns an opaque handle, or NULL on error.
///
/// # Safety
/// - `data_dir`, `stem`, and `lang` must be valid NUL-terminated C strings.
/// - `out_info` may be NULL or point to a writable `CharlotteCardInfo`.
/// - `err_buf` may be NULL or point to `err_buf_len` writable bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn charlotte_card_open(
    data_dir: *const c_char,
    stem: *const c_char,
    lang: *const c_char,
    width: u32,
    height: u32,
    out_info: *mut CharlotteCardInfo,
    err_buf: *mut c_char,
    err_buf_len: usize,
) -> *mut CharlotteCardContext {
    let result = catch_unwind(AssertUnwindSafe(|| -> Result<Box<CharlotteCardContext>, String> {
        let data_dir_str = unsafe { cstr_to_str(data_dir, "data_dir") }.map_err(|(_, m)| m)?;
        let stem_str = unsafe { cstr_to_str(stem, "stem") }.map_err(|(_, m)| m)?;
        let lang_str = unsafe { cstr_to_str(lang, "lang") }.map_err(|(_, m)| m)?;

        if width == 0 || height == 0 {
            return Err(format!("invalid frame dimensions {width}x{height}"));
        }
        if !out_info.is_null() && !out_info.is_aligned() {
            return Err("misaligned out_info pointer".to_owned());
        }
        let w = width as usize;
        let h = height as usize;
        if checked_frame_f32_len(w, h, 4).is_none() {
            return Err(format!(
                "frame dimensions {width}x{height} exceed addressable buffer size"
            ));
        }

        let card = Card::open(Path::new(data_dir_str), stem_str).map_err(|e| e.to_string())?;
        if !card.text().has_language(lang_str) {
            return Err(format!(
                "language '{lang_str}' not available in card '{stem_str}'"
            ));
        }

        let frame_count = u32::try_from(card.frame_count())
            .map_err(|_| "card frame count exceeds u32::MAX".to_owned())?;

        let mut sound_file = [0 as c_char; CHARLOTTE_CARD_SOUND_FILE_MAX];
        let (has_sound, sound_start_seconds, sound_gain) = if let Some(sound) = card.sound() {
            let bytes = sound.file.as_bytes();
            if bytes.len() >= CHARLOTTE_CARD_SOUND_FILE_MAX {
                return Err(format!(
                    "sound filename '{}' exceeds {} bytes",
                    sound.file,
                    CHARLOTTE_CARD_SOUND_FILE_MAX - 1
                ));
            }
            for (dst, &b) in sound_file.iter_mut().zip(bytes) {
                *dst = b as c_char;
            }
            (true, sound.start, sound.gain)
        } else {
            (false, 0.0, 0.0)
        };

        if !out_info.is_null() {
            let info = CharlotteCardInfo {
                first_frame: card.first_frame(),
                last_frame: card.last_frame(),
                frame_count,
                width,
                height,
                has_sound,
                sound_start_seconds,
                sound_gain,
                sound_file,
            };
            // SAFETY: Caller guarantees `out_info` is valid for writes when non-NULL.
            unsafe { ptr::write(out_info, info) };
        }

        Ok(Box::new(CharlotteCardContext {
            card,
            language: lang_str.to_owned(),
            width: w,
            height: h,
        }))
    }));

    match result {
        Ok(Ok(ctx)) => {
            unsafe { write_err_buf(err_buf, err_buf_len, "") };
            Box::into_raw(ctx)
        }
        Ok(Err(msg)) => {
            unsafe { write_err_buf(err_buf, err_buf_len, &msg) };
            ptr::null_mut()
        }
        Err(_) => {
            unsafe { write_err_buf(err_buf, err_buf_len, "internal panic in charlotte_card_open") };
            ptr::null_mut()
        }
    }
}

/// Generates the full ASS v4+ text script for the opened card.
///
/// # Safety
/// - `ctx` must be a valid pointer returned by `charlotte_card_open`.
/// - `out_ass_utf8` and `out_len` must be valid writable pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn charlotte_card_generate_text_ass(
    ctx: *const CharlotteCardContext,
    out_ass_utf8: *mut *mut c_char,
    out_len: *mut usize,
) -> CharlotteCardStatus {
    let result = catch_unwind(AssertUnwindSafe(|| -> CharlotteCardStatus {
        if !out_ass_utf8.is_null() && !out_ass_utf8.is_aligned() {
            return CharlotteCardStatus::ErrInvalidArgument;
        }
        if !out_len.is_null() && !out_len.is_aligned() {
            return CharlotteCardStatus::ErrInvalidArgument;
        }
        if !out_ass_utf8.is_null() {
            unsafe { *out_ass_utf8 = ptr::null_mut() };
        }
        if !out_len.is_null() {
            unsafe { *out_len = 0 };
        }
        if ctx.is_null() || out_ass_utf8.is_null() || out_len.is_null() {
            return CharlotteCardStatus::ErrNullPointer;
        }
        if !ctx.is_aligned() {
            return CharlotteCardStatus::ErrInvalidArgument;
        }
        // SAFETY: `ctx` is non-NULL and immutable for the duration of the call.
        let context = unsafe { &*ctx };
        let script = match context.card.script(&context.language) {
            Ok(s) => s,
            Err(ref e) => return CharlotteCardStatus::from(e),
        };
        let byte_len = script.len();
        let Ok(cstring) = CString::new(script) else {
            return CharlotteCardStatus::ErrParse;
        };
        unsafe {
            *out_len = byte_len;
            *out_ass_utf8 = cstring.into_raw();
        }
        CharlotteCardStatus::Ok
    }));

    result.unwrap_or(CharlotteCardStatus::ErrInternalPanic)
}

/// Releases a string allocated by `charlotte_card_generate_text_ass`.
///
/// # Safety
/// - `ptr` must be NULL or a pointer previously returned by `charlotte_card_generate_text_ass`
///   and not yet freed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn charlotte_card_free_string(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller hands ownership back to Rust.
        unsafe {
            drop(CString::from_raw(ptr));
        }
    }));
}

/// Renders one card frame into a premultiplied RGBA `f32` buffer.
///
/// # Safety
/// - `ctx` must be a valid pointer returned by `charlotte_card_open`.
/// - `out_rgba` must point to at least `out_rgba_len` writable `f32` elements.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn charlotte_card_render_frame(
    ctx: *const CharlotteCardContext,
    frame_index: u32,
    out_rgba: *mut f32,
    out_rgba_len: usize,
) -> CharlotteCardStatus {
    let result = catch_unwind(AssertUnwindSafe(|| -> CharlotteCardStatus {
        if ctx.is_null() || out_rgba.is_null() {
            return CharlotteCardStatus::ErrNullPointer;
        }
        if !ctx.is_aligned() || !out_rgba.is_aligned() {
            return CharlotteCardStatus::ErrInvalidArgument;
        }
        // SAFETY: `ctx` is non-NULL, aligned, and thread-safe (`Send + Sync`).
        let context = unsafe { &*ctx };
        let Some(needed) = checked_frame_f32_len(context.width, context.height, 4) else {
            return CharlotteCardStatus::ErrInvalidArgument;
        };
        if out_rgba_len < needed {
            return CharlotteCardStatus::ErrBufferTooSmall;
        }

        // SAFETY: Caller guarantees `out_rgba` has at least `out_rgba_len >= needed` floats.
        let slice = unsafe { std::slice::from_raw_parts_mut(out_rgba, needed) };
        let (pixels, rem) = slice.as_chunks_mut::<4>();
        debug_assert!(rem.is_empty());

        match context.card.render_rgba(
            frame_index as usize,
            &context.language,
            context.width,
            context.height,
            pixels,
        ) {
            Ok(()) => CharlotteCardStatus::Ok,
            Err(ref e) => CharlotteCardStatus::from(e),
        }
    }));

    result.unwrap_or(CharlotteCardStatus::ErrInternalPanic)
}

/// Composites one card frame directly onto a caller-owned RGB `f32` frame in place,
/// with optional libass over-black and over-white burn buffers matching `cards/bake.py`.
///
/// # Safety
/// - `ctx` must be a valid pointer returned by `charlotte_card_open`.
/// - `inout_rgb` must point to at least `rgb_len` writable `f32` elements.
/// - `text_over_black_rgb` and `text_over_white_rgb` must either both be NULL, or both
///   point to at least `burns_len` readable `f32` elements.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn charlotte_card_composite_frame_rgb(
    ctx: *const CharlotteCardContext,
    frame_index: u32,
    inout_rgb: *mut f32,
    rgb_len: usize,
    text_over_black_rgb: *const f32,
    text_over_white_rgb: *const f32,
    burns_len: usize,
) -> CharlotteCardStatus {
    let result = catch_unwind(AssertUnwindSafe(|| -> CharlotteCardStatus {
        if ctx.is_null() || inout_rgb.is_null() {
            return CharlotteCardStatus::ErrNullPointer;
        }
        if !ctx.is_aligned() || !inout_rgb.is_aligned() {
            return CharlotteCardStatus::ErrInvalidArgument;
        }
        // SAFETY: `ctx` is non-NULL, aligned, and thread-safe (`Send + Sync`).
        let context = unsafe { &*ctx };
        let Some(needed) = checked_frame_f32_len(context.width, context.height, 3) else {
            return CharlotteCardStatus::ErrInvalidArgument;
        };
        if rgb_len < needed {
            return CharlotteCardStatus::ErrBufferTooSmall;
        }

        let burns = match (text_over_black_rgb.is_null(), text_over_white_rgb.is_null()) {
            (true, true) => None,
            (false, false) => {
                if !text_over_black_rgb.is_aligned() || !text_over_white_rgb.is_aligned() {
                    return CharlotteCardStatus::ErrInvalidArgument;
                }
                if burns_len < needed {
                    return CharlotteCardStatus::ErrBufferTooSmall;
                }
                if ranges_overlap(inout_rgb.cast_const(), text_over_black_rgb, needed)
                    || ranges_overlap(inout_rgb.cast_const(), text_over_white_rgb, needed)
                {
                    return CharlotteCardStatus::ErrInvalidArgument;
                }
                let black = unsafe { std::slice::from_raw_parts(text_over_black_rgb, needed) };
                let white = unsafe { std::slice::from_raw_parts(text_over_white_rgb, needed) };
                Some((black.as_chunks::<3>().0, white.as_chunks::<3>().0))
            }
            _ => return CharlotteCardStatus::ErrInvalidArgument,
        };

        // SAFETY: Caller guarantees `inout_rgb` has at least `rgb_len >= needed` floats.
        let rgb_slice = unsafe { std::slice::from_raw_parts_mut(inout_rgb, needed) };
        let (pixels, rem) = rgb_slice.as_chunks_mut::<3>();
        debug_assert!(rem.is_empty());

        match context.card.composite_rgb(
            frame_index as usize,
            &context.language,
            context.width,
            context.height,
            pixels,
            burns,
        ) {
            Ok(()) => CharlotteCardStatus::Ok,
            Err(ref e) => CharlotteCardStatus::from(e),
        }
    }));

    result.unwrap_or(CharlotteCardStatus::ErrInternalPanic)
}

/// Closes a card context and releases all owned resources. Passing NULL is a safe no-op.
///
/// # Safety
/// - `ctx` must be NULL or a pointer previously returned by `charlotte_card_open` and not yet closed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn charlotte_card_close(ctx: *mut CharlotteCardContext) {
    if ctx.is_null() {
        return;
    }
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller transfers ownership back to Rust for destruction.
        unsafe {
            drop(Box::from_raw(ctx));
        }
    }));
}
