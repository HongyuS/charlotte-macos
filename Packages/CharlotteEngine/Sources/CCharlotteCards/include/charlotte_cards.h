/*
 * Charlotte for macOS — Animated Name Card Renderer C ABI
 * Copyright (C) 2026 Charlotte for macOS contributors
 * Derived from The-Steambird/charlotte (GPL-3.0-only)
 *
 * Synchronized with Rust/charlotte-cards/include/charlotte_cards.h.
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
 */
typedef struct CharlotteCardContext CharlotteCardContext;

/**
 * Timeline and optional audio cue metadata for an opened name card.
 */
typedef struct CharlotteCardInfo {
    uint32_t first_frame;
    uint32_t last_frame;
    uint32_t frame_count;
    uint32_t width;
    uint32_t height;
    bool has_sound;
    double sound_start_seconds;
    double sound_gain;
    char sound_file[CHARLOTTE_CARD_SOUND_FILE_MAX];
} CharlotteCardInfo;

const char *__null_terminated charlotte_card_status_message(CharlotteCardStatus status);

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

CharlotteCardStatus charlotte_card_generate_text_ass(
    const CharlotteCardContext *__single ctx,
    char *__counted_by_or_null(*out_len) *__single out_ass_utf8,
    size_t *__single out_len
);

void charlotte_card_free_string(char *__unsafe_indexable ptr);

CharlotteCardStatus charlotte_card_render_frame(
    const CharlotteCardContext *__single ctx,
    uint32_t frame_index,
    float *__counted_by(out_rgba_len) out_rgba,
    size_t out_rgba_len
);

CharlotteCardStatus charlotte_card_composite_frame_rgb(
    const CharlotteCardContext *__single ctx,
    uint32_t frame_index,
    float *__counted_by(rgb_len) inout_rgb,
    size_t rgb_len,
    const float *__counted_by_or_null(burns_len) text_over_black_rgb,
    const float *__counted_by_or_null(burns_len) text_over_white_rgb,
    size_t burns_len
);

void charlotte_card_close(CharlotteCardContext *__single ctx);

#ifdef __cplusplus
}
#endif

#endif /* CHARLOTTE_CARDS_H */
