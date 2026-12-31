/*
 * Charlotte for macOS — HarfBuzz Font Subsetting C Bridge
 * Copyright (C) 2026 Charlotte for macOS contributors
 * SPDX-License-Identifier: GPL-3.0-only
 */

#ifndef CHARLOTTE_HB_BRIDGE_H
#define CHARLOTTE_HB_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/** Returns true if HarfBuzzSubset.xcframework is linked in this build. */
bool charlotte_hb_is_available(void);

/** Returns HarfBuzz version string if linked, or "unavailable" otherwise. */
const char *charlotte_hb_version_string(void);

/**
 * Subsets the TrueType/OpenType font at `font_path` to retain `codepoints[0..<codepoint_count]`.
 *
 * On success returns 0 and allocates `*out_bytes` (`*out_len` bytes), which caller must free via
 * `charlotte_hb_free_bytes()`. Returns a non-zero error code on failure.
 */
int charlotte_hb_subset_font_file(
    const char *font_path,
    const uint32_t *codepoints,
    size_t codepoint_count,
    uint8_t **out_bytes,
    size_t *out_len
);

/** Releases a byte buffer returned by `charlotte_hb_subset_font_file()`. */
void charlotte_hb_free_bytes(uint8_t *ptr);

#ifdef __cplusplus
}
#endif

#endif /* CHARLOTTE_HB_BRIDGE_H */
