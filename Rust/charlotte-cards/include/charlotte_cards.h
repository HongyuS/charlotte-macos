/*
 * Charlotte for macOS — Animated Name Card Renderer C ABI
 * Copyright (C) 2026 Charlotte for macOS contributors
 * Derived from The-Steambird/charlotte (GPL-3.0-only)
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, version 3 of the License.
 */

#ifndef CHARLOTTE_CARDS_H
#define CHARLOTTE_CARDS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#if defined(__has_include) && __has_include(<ptrcheck.h>)
#include <ptrcheck.h>
__ptrcheck_abi_assume_single()
#else
#define __counted_by(N)
#define __counted_by_or_null(N)
#define __sized_by(N)
#define __sized_by_or_null(N)
#define __null_terminated
#define __single
#define __unsafe_indexable
#endif

#ifdef __cplusplus
extern "C" {
#endif

/** Maximum byte capacity (including NUL terminator) for CharlotteCardInfo.sound_file. */
#define CHARLOTTE_CARD_SOUND_FILE_MAX 256

/**
 * Status codes returned by charlotte-cards C-ABI functions.
 */
typedef enum CharlotteCardStatus {
    CHARLOTTE_CARD_OK = 0,
    CHARLOTTE_CARD_ERR_NULL_POINTER = 1,
    CHARLOTTE_CARD_ERR_INVALID_UTF8 = 2,
    CHARLOTTE_CARD_ERR_INVALID_ARGUMENT = 3,
    CHARLOTTE_CARD_ERR_NOT_FOUND = 4,
    CHARLOTTE_CARD_ERR_IO = 5,
    CHARLOTTE_CARD_ERR_PARSE = 6,
    CHARLOTTE_CARD_ERR_FRAME_OUT_OF_RANGE = 7,
    CHARLOTTE_CARD_ERR_BUFFER_TOO_SMALL = 8,
    CHARLOTTE_CARD_ERR_RENDER = 9,
    CHARLOTTE_CARD_ERR_INTERNAL_PANIC = 10,
} CharlotteCardStatus;

/**
 * Opaque, thread-safe animated name card context.
 *
 * Once opened via charlotte_card_open(), read/render operations on a
 * `const CharlotteCardContext *` are safe to call concurrently across threads
 * for independent frames. Destroy with charlotte_card_close() only after all
 * concurrent calls have returned.
 */
typedef struct CharlotteCardContext CharlotteCardContext;

/**
 * Timeline and optional audio cue metadata for an opened name card.
 */
typedef struct CharlotteCardInfo {
    /** 0-based video frame index where the card begins. */
    uint32_t first_frame;
    /** Inclusive 0-based video frame index where the card ends. */
    uint32_t last_frame;
    /** Number of card frames (valid `frame_index` values are `0 .. frame_count - 1`). */
    uint32_t frame_count;
    /** Target frame width in pixels configured at open time. */
    uint32_t width;
    /** Target frame height in pixels configured at open time. */
    uint32_t height;
    /** True if this card carries an accompanying sound effect cue. */
    bool has_sound;
    /** Delay in seconds from cutscene start when the sound effect plays (0.0 if !has_sound). */
    double sound_start_seconds;
    /** Linear gain multiplier for the sound effect (0.0 if !has_sound). */
    double sound_gain;
    /**
     * NUL-terminated filename relative to `<data_dir>/sounds/` (empty string if !has_sound).
     */
    char sound_file[CHARLOTTE_CARD_SOUND_FILE_MAX];
} CharlotteCardInfo;

/**
 * Returns a static NUL-terminated description for a status code.
 */
const char *__null_terminated charlotte_card_status_message(CharlotteCardStatus status);

/**
 * Opens a name card display list (`<data_dir>/<shared_stem>.json`) and configures
 * rendering for `(width, height)` in subtitle language `lang`.
 *
 * `_Boy` and `_Girl` suffixes on `stem` are stripped automatically to match shared
 * traveler card exports. Path separators and `..` segments in `stem` are rejected.
 *
 * On failure, returns NULL and, if `err_buf != NULL && err_buf_len > 0`, writes a
 * NUL-terminated UTF-8 error diagnostic into `err_buf`.
 *
 * Ownership: caller must release a non-NULL handle with charlotte_card_close().
 */
CharlotteCardContext *__single charlotte_card_open(
    const char *__null_terminated data_dir,
    const char *__null_terminated stem,
    const char *__null_terminated lang,
    uint32_t width,
    uint32_t height,
    CharlotteCardInfo *__single out_info,
    char *__counted_by_or_null(err_buf_len) err_buf,
    size_t err_buf_len
);

/**
 * Generates the complete ASS v4+ text script (header + 10-layer Unity Shadow/Outline
 * Dialogue events) for the opened card and configured language.
 *
 * On success:
 * - `*out_ass_utf8` receives a heap-allocated, NUL-terminated UTF-8 buffer of
 *   `*out_len` bytes (excluding the trailing NUL byte).
 * - Caller must release `*out_ass_utf8` with charlotte_card_free_string().
 *
 * On failure, sets `*out_ass_utf8 = NULL` and `*out_len = 0` when non-NULL.
 */
CharlotteCardStatus charlotte_card_generate_text_ass(
    const CharlotteCardContext *__single ctx,
    char *__counted_by_or_null(*out_len) *__single out_ass_utf8,
    size_t *__single out_len
);

/**
 * Releases a UTF-8 string allocated by charlotte_card_generate_text_ass().
 * Passing NULL is a safe no-op.
 */
void charlotte_card_free_string(char *__unsafe_indexable ptr);

/**
 * Renders a single card frame's shader and starfield layers into a caller-owned
 * premultiplied RGBA float buffer.
 *
 * Buffer layout & alpha convention (matching upstream `cards/rasterizer` and `cards/bake.py`):
 * - `out_rgba` must hold at least `width * height * 4` IEEE-754 `float` values
 *   in row-major `[R, G, B, A]` order, values in `[0.0, 1.0]`.
 * - RGB channels are **premultiplied** (and clamped to `1.0` after each draw to match
 *   the game's 8-bit render target).
 * - Additive particle shaders (`_SrcBlendMode=5, _DstBlendMode=1`) contribute
 *   `RGB > 0` with `A == 0`, so standard premultiplied Porter-Duff compositing
 *   (`dst_rgb = min(1.0, dst_rgb * (1.0 - A) + RGB)`) preserves both alpha-blended
 *   elements and additive light glows.
 * - `"ass"` text steps are not baked by this function (libass renders the script from
 *   charlotte_card_generate_text_ass()). For bit-exact `cards/bake.py` parity when
 *   shader passes interleave after text or clamp over bright video pixels, use
 *   charlotte_card_composite_frame_rgb().
 */
CharlotteCardStatus charlotte_card_render_frame(
    const CharlotteCardContext *__single ctx,
    uint32_t frame_index,
    float *__counted_by(out_rgba_len) out_rgba,
    size_t out_rgba_len
);

/**
 * Composites a single card frame directly onto a caller-owned RGB video frame in place,
 * preserving exact upstream `cards/bake.py` per-draw `[0.0, 1.0]` clamping and exact
 * interleaving of `"ass"` text burns between pre-text and post-text shader passes.
 *
 * - `inout_rgb` must hold at least `width * height * 3` IEEE-754 `float` values in
 *   row-major `[R, G, B]` order (clipped to `[0.0, 1.0]` at entry).
 * - `text_over_black_rgb` and `text_over_white_rgb` are optional buffers of at least
 *   `width * height * 3` floats in `[0.0, 1.0]` representing libass text burned over
 *   solid black and solid white (`over(back, black, white) = back * (white - black) + black`).
 *   Pass both as NULL with `burns_len == 0` to omit text compositing.
 */
CharlotteCardStatus charlotte_card_composite_frame_rgb(
    const CharlotteCardContext *__single ctx,
    uint32_t frame_index,
    float *__counted_by(rgb_len) inout_rgb,
    size_t rgb_len,
    const float *__counted_by_or_null(burns_len) text_over_black_rgb,
    const float *__counted_by_or_null(burns_len) text_over_white_rgb,
    size_t burns_len
);

/**
 * Closes a card context and frees all owned memory and cached textures.
 * Passing NULL is a safe no-op.
 */
void charlotte_card_close(CharlotteCardContext *__single ctx);

#ifdef __cplusplus
}
#endif

#endif /* CHARLOTTE_CARDS_H */
