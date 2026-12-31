// Charlotte for macOS — Animated Name Card Renderer
// Copyright (C) 2026 Charlotte for macOS contributors
// Derived from The-Steambird/charlotte (GPL-3.0-only)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, version 3 of the License.

//! Lazy `.npz` texture cache and OpenCV `INTER_AREA`-equivalent downsampling.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::{Arc, RwLock};

use crate::npy::read_npz_rgba_mip;
use crate::texture::{Image, Wrap};
use crate::{CardError, Result};

/// Precomputed axis weights matching OpenCV's `INTER_AREA` downsampling.
#[derive(Debug, Clone)]
pub struct AreaWeights {
    pub origin: usize,
    pub max_index: usize,
    pub taps: usize,
    pub target_len: usize,
    /// Flattened `[tap * target_len + out_idx]`.
    pub index: Vec<usize>,
    /// Flattened `[tap * target_len + out_idx]`.
    pub weight: Vec<f32>,
}

/// Computes how target pixels `start..stop` average an axis of `source` pixels down to `target`,
/// matching OpenCV's `INTER_AREA` and `cards/textures.py::area_weights`.
pub fn area_weights(source: usize, target: usize, start: usize, stop: usize) -> AreaWeights {
    let scale = source as f64 / target as f64;
    let origin = ((start as f64) * scale).floor() as usize;
    let target_len = stop.saturating_sub(start);
    let taps = (scale.ceil() as usize) + 1;
    let mut index = vec![0usize; taps * target_len];
    let mut weight = vec![0.0f32; taps * target_len];
    let mut max_index = 0usize;

    for out_i in 0..target_len {
        let out_coord = (start + out_i) as f64;
        let low = out_coord * scale;
        let high = (out_coord + 1.0) * scale;
        let base_pixel = low.floor() as i64;
        for tap in 0..taps {
            let pixel = base_pixel + tap as i64;
            let pixel_f = pixel as f64;
            let share = high.min(pixel_f + 1.0) - low.max(pixel_f);
            let slot = tap * target_len + out_i;
            if pixel >= 0 && (pixel as usize) < source && share > 0.0 {
                let rel = (pixel as usize) - origin;
                index[slot] = rel;
                weight[slot] = (share / scale) as f32;
                if rel > max_index {
                    max_index = rel;
                }
            }
        }
    }

    AreaWeights {
        origin,
        max_index,
        taps,
        target_len,
        index,
        weight,
    }
}

/// Averages a row-major `in_height x in_width` image down using `rows` and `columns` area weights.
pub fn shrink<const C: usize>(
    image: &[[f32; C]],
    in_width: usize,
    rows: &AreaWeights,
    columns: &AreaWeights,
) -> Vec<[f32; C]> {
    let out_h = rows.target_len;
    let out_w = columns.target_len;
    if out_h == 0 || out_w == 0 {
        return Vec::new();
    }

    // Vertical pass: `tall[out_y, in_x] = sum_tap row_weight[tap, out_y] * image[row_idx, in_x]`.
    let mut tall = vec![[0.0f32; C]; out_h * in_width];
    for tap in 0..rows.taps {
        let tap_offset = tap * out_h;
        for out_y in 0..out_h {
            let w = rows.weight[tap_offset + out_y];
            if w == 0.0 {
                continue;
            }
            let src_y = rows.index[tap_offset + out_y];
            let src_row = &image[src_y * in_width..(src_y + 1) * in_width];
            let dst_row = &mut tall[out_y * in_width..(out_y + 1) * in_width];
            for (dst_px, src_px) in dst_row.iter_mut().zip(src_row) {
                for ch in 0..C {
                    dst_px[ch] += w * src_px[ch];
                }
            }
        }
    }

    // Horizontal pass: `out[out_y, out_x] = sum_tap col_weight[tap, out_x] * tall[out_y, col_idx]`.
    let mut out = vec![[0.0f32; C]; out_h * out_w];
    for tap in 0..columns.taps {
        let tap_offset = tap * out_w;
        for out_y in 0..out_h {
            let src_row = &tall[out_y * in_width..(out_y + 1) * in_width];
            let dst_row = &mut out[out_y * out_w..(out_y + 1) * out_w];
            for out_x in 0..out_w {
                let w = columns.weight[tap_offset + out_x];
                if w == 0.0 {
                    continue;
                }
                let src_px = &src_row[columns.index[tap_offset + out_x]];
                let dst_px = &mut dst_row[out_x];
                for ch in 0..C {
                    dst_px[ch] += w * src_px[ch];
                }
            }
        }
    }

    out
}

/// Validates that a relative texture or card asset name cannot traverse directories.
pub fn validate_asset_name(name: &str, kind: &str) -> Result<()> {
    if name.is_empty()
        || name == "."
        || name.contains('/')
        || name.contains('\\')
        || name.contains("..")
        || name.contains('\0')
    {
        return Err(CardError::InvalidArgument(format!(
            "invalid {kind} name: {name}"
        )));
    }
    Ok(())
}

/// Thread-safe lazy texture cache backed by `.npz` archives in `<data_dir>/textures/`.
pub struct Textures {
    folder: PathBuf,
    wraps: HashMap<String, [Wrap; 2]>,
    linear: HashSet<String>,
    loaded: RwLock<HashMap<(String, usize), Arc<Image>>>,
}

impl Textures {
    pub fn new(
        folder: PathBuf,
        clamped: &[String],
        linear: &[String],
        wraps_raw: &HashMap<String, [String; 2]>,
    ) -> Result<Self> {
        let mut wraps = HashMap::with_capacity(clamped.len() + wraps_raw.len());
        for name in clamped {
            wraps.insert(name.clone(), [Wrap::Clamp, Wrap::Clamp]);
        }
        for (name, pair) in wraps_raw {
            wraps.insert(
                name.clone(),
                [Wrap::from_name(&pair[0])?, Wrap::from_name(&pair[1])?],
            );
        }
        Ok(Self {
            folder,
            wraps,
            linear: linear.iter().cloned().collect(),
            loaded: RwLock::new(HashMap::new()),
        })
    }

    /// Loads (or retrieves from cache) a texture at the given mip level.
    pub fn get(&self, name: &str, level: usize) -> Result<Arc<Image>> {
        validate_asset_name(name, "texture")?;
        let key = (name.to_owned(), level);

        if let Ok(guard) = self.loaded.read()
            && let Some(img) = guard.get(&key)
        {
            return Ok(Arc::clone(img));
        }

        let path = self.folder.join(format!("{name}.npz"));
        let (height, width, pixels) = read_npz_rgba_mip(&path, level)?;
        let wraps = self
            .wraps
            .get(name)
            .copied()
            .unwrap_or([Wrap::Repeat, Wrap::Repeat]);
        let is_linear = self.linear.contains(name);
        let image = Arc::new(Image::new(pixels, width, height, wraps, is_linear)?);

        if let Ok(mut guard) = self.loaded.write() {
            Ok(Arc::clone(guard.entry(key).or_insert(image)))
        } else {
            Ok(image)
        }
    }
}
