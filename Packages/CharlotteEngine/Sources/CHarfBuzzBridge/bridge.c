/*
 * Charlotte for macOS — HarfBuzz Font Subsetting C Bridge Implementation
 * Copyright (C) 2026 Charlotte for macOS contributors
 * SPDX-License-Identifier: GPL-3.0-only
 */

#include "charlotte_hb_bridge.h"
#include <stdlib.h>
#include <string.h>

#ifdef CHARLOTTE_HAS_HARFBUZZ_SUBSET
#include <hb.h>
#include <hb-subset.h>
#endif

bool charlotte_hb_is_available(void) {
#ifdef CHARLOTTE_HAS_HARFBUZZ_SUBSET
    return true;
#else
    return false;
#endif
}

const char *charlotte_hb_version_string(void) {
#ifdef CHARLOTTE_HAS_HARFBUZZ_SUBSET
    return hb_version_string();
#else
    return "unavailable";
#endif
}

int charlotte_hb_subset_font_file(
    const char *font_path,
    const uint32_t *codepoints,
    size_t codepoint_count,
    uint8_t **out_bytes,
    size_t *out_len
) {
    if (out_bytes) {
        *out_bytes = NULL;
    }
    if (out_len) {
        *out_len = 0;
    }
#ifndef CHARLOTTE_HAS_HARFBUZZ_SUBSET
    (void)font_path;
    (void)codepoints;
    (void)codepoint_count;
    return -1;
#else
    if (!font_path || !out_bytes || !out_len) {
        return 1;
    }
    if (codepoint_count > 0 && !codepoints) {
        return 1;
    }

    hb_blob_t *blob = hb_blob_create_from_file_or_fail(font_path);
    if (!blob) {
        return 2;
    }

    hb_face_t *face = hb_face_create(blob, 0);
    hb_blob_destroy(blob);
    if (!face) {
        return 3;
    }

    hb_subset_input_t *input = hb_subset_input_create_or_fail();
    if (!input) {
        hb_face_destroy(face);
        return 4;
    }

    hb_set_t *unicode_set = hb_subset_input_unicode_set(input);
    if (unicode_set) {
        for (size_t i = 0; i < codepoint_count; ++i) {
            hb_set_add(unicode_set, (hb_codepoint_t)codepoints[i]);
        }
    }

    hb_face_t *subset_face = hb_subset_or_fail(face, input);
    hb_subset_input_destroy(input);
    hb_face_destroy(face);
    if (!subset_face) {
        return 5;
    }

    hb_blob_t *out_blob = hb_face_reference_blob(subset_face);
    hb_face_destroy(subset_face);
    if (!out_blob) {
        return 6;
    }

    unsigned int raw_len = 0;
    const char *raw_data = hb_blob_get_data(out_blob, &raw_len);
    if (!raw_data || raw_len == 0) {
        hb_blob_destroy(out_blob);
        return 7;
    }

    uint8_t *copy = (uint8_t *)malloc((size_t)raw_len);
    if (!copy) {
        hb_blob_destroy(out_blob);
        return 8;
    }
    memcpy(copy, raw_data, (size_t)raw_len);
    hb_blob_destroy(out_blob);

    *out_bytes = copy;
    *out_len = (size_t)raw_len;
    return 0;
#endif
}

void charlotte_hb_free_bytes(uint8_t *ptr) {
    free(ptr);
}
