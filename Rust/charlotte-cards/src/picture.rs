// Charlotte for macOS — Animated Name Card Renderer
// Copyright (C) 2026 Charlotte for macOS contributors
// Derived from The-Steambird/charlotte (GPL-3.0-only)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, version 3 of the License.

//! SmoothMask evaluation (with 9-slice and horizontal fill) and supersampled
//! layer blending onto RGB or premultiplied RGBA framebuffers.

use std::sync::Arc;

use crate::geometry::{CornerMap, Layer, SCREEN, Shape};
use crate::shaders::{Pixel, Port};
use crate::texture::Image;
use crate::{CardError, Result};

/// Where a 9-sliced sprite is read along one axis. The borders are shares of the mask's rect and of
/// the sprite.
struct NineSlice {
    near: f32,
    far: f32,
    sprite_near: f32,
    sprite_far: f32,
    /// Where the middle piece ends, its share of the rect and its share of the sprite.
    end: f32,
    middle: f32,
    sprite_middle: f32,
}

impl NineSlice {
    fn new(near: f64, far: f64, sprite_near: f64, sprite_far: f64) -> Self {
        Self {
            near: near as f32,
            far: far as f32,
            sprite_near: sprite_near as f32,
            sprite_far: sprite_far as f32,
            end: (1.0 - far) as f32,
            middle: (1.0 - near - far) as f32,
            sprite_middle: (1.0 - sprite_near - sprite_far) as f32,
        }
    }

    fn at(&self, place: f32) -> f32 {
        if place < self.near {
            place / self.near * self.sprite_near
        } else if place > self.end {
            1.0 - (1.0 - place) / self.far * self.sprite_far
        } else {
            self.sprite_near + (place - self.near) / self.middle * self.sprite_middle
        }
    }
}

/// What a SmoothMask lets through, as the game's `UNITY_UI_SMOOTHMASK` programs give it with no
/// soft edge.
pub struct Mask {
    image: Arc<Image>,
    corner_map: CornerMap,
    fill: f32,
    slices: Option<[NineSlice; 2]>,
}

impl Mask {
    /// `corner_map` maps screen pixels to mask UV; `fill` is the horizontal fill fraction shown
    /// from the left. `slices` holds `(rect, sprite)` borders in Unity's `(left, bottom, right, top)`
    /// order for a 9-sliced mask.
    pub fn new(
        image: Arc<Image>,
        corner_map: CornerMap,
        fill: f64,
        slices: Option<([f64; 4], [f64; 4])>,
    ) -> Self {
        let slices = slices.map(|(rect, sprite)| {
            [0, 1].map(|axis| {
                NineSlice::new(rect[axis], rect[axis + 2], sprite[axis], sprite[axis + 2])
            })
        });
        Self {
            image,
            corner_map,
            fill: fill as f32,
            slices,
        }
    }

    fn cover(&self, x: f64, y: f64) -> f32 {
        let (u, v) = self.corner_map.at(x, y);
        let (u, v) = (u as f32, v as f32);
        if !(0.0..=1.0).contains(&u) || !(0.0..=1.0).contains(&v) || u > self.fill {
            return 0.0;
        }
        let (u, v) = match &self.slices {
            Some([across, along]) => (across.at(u), along.at(v)),
            None => (u, v),
        };
        self.image.read(self.image.spot(u, v), 3)
    }
}

/// How a shape is painted onto a picture. It is worked out on a grid `fine` times the picture's and
/// averaged down, and `tile` is the left, bottom, width and height of a sprite sheet's part.
pub struct Paint<'a> {
    pub port: &'a dyn Port,
    pub alpha: f32,
    pub tile: [f32; 4],
    pub fine: usize,
    pub mask: Option<&'a Mask>,
}

impl Paint<'_> {
    /// The pixels a layer covers in the grid's row `down`, each with its column and what the mask
    /// lets through there. `scale` takes the 1440p screen to the grid.
    fn row_pixels(
        &self,
        layer: &Layer,
        down: usize,
        scale: f64,
    ) -> impl Iterator<Item = (Pixel, usize, f32)> {
        let area = layer.area;
        let y = down as f64 + 0.5;
        let screen_y = (1.0 - y / (SCREEN[1] * scale)) as f32;
        let start = (down - area.top) * area.width();
        let [tile_left, tile_bottom, tile_width, tile_height] = self.tile;
        let covered = (0..area.width()).filter(move |across| layer.covered[start + across]);
        covered.filter_map(move |across| {
            let column = area.left + across;
            let x = column as f64 + 0.5;
            // The port runs only where the mask lets something through.
            let cover = self.mask.map_or(1.0, |mask| mask.cover(x, y));
            if cover <= 0.0 {
                return None;
            }
            let [u, v, alpha] = layer.reads[start + across];
            let pixel = Pixel {
                u: tile_left + u * tile_width,
                v: tile_bottom + v * tile_height,
                alpha: alpha * self.alpha,
                screen: [(x / (SCREEN[0] * scale)) as f32, screen_y],
            };
            Some((pixel, column, cover))
        })
    }
}

/// Target framebuffer pixel blending policy (RGB in-place vs premultiplied RGBA overlay).
pub trait PixelTarget {
    fn height(&self) -> usize;
    fn width(&self) -> usize;
    fn blend_at(&mut self, index: usize, light: [f32; 4]);
}

/// In-place RGB float framebuffer matching upstream `cards/rasterizer/src/picture.rs`.
pub struct PictureRgb<'a> {
    pub pixels: &'a mut [[f32; 3]],
    pub height: usize,
    pub width: usize,
}

impl PixelTarget for PictureRgb<'_> {
    #[inline(always)]
    fn height(&self) -> usize {
        self.height
    }

    #[inline(always)]
    fn width(&self) -> usize {
        self.width
    }

    #[inline(always)]
    fn blend_at(&mut self, index: usize, light: [f32; 4]) {
        blend_rgb(&mut self.pixels[index], light);
    }
}

/// Premultiplied RGBA float framebuffer for standalone overlay rendering.
pub struct PictureRgba<'a> {
    pub pixels: &'a mut [[f32; 4]],
    pub height: usize,
    pub width: usize,
}

impl PixelTarget for PictureRgba<'_> {
    #[inline(always)]
    fn height(&self) -> usize {
        self.height
    }

    #[inline(always)]
    fn width(&self) -> usize {
        self.width
    }

    #[inline(always)]
    fn blend_at(&mut self, index: usize, light: [f32; 4]) {
        blend_rgba(&mut self.pixels[index], light);
    }
}

/// Maximum allowed supersampling factor (`drawn_at / height`) to prevent overflow/OOM DoS.
pub const MAX_SUPERSAMPLE_FINE: usize = 64;

/// Draws `shape` with `paint` onto any `PixelTarget`.
pub fn draw_onto<T: PixelTarget>(target: &mut T, shape: &Shape, paint: &Paint) -> Result<()> {
    let fine = paint.fine;
    if fine == 0 || fine > MAX_SUPERSAMPLE_FINE {
        return Err(CardError::InvalidArgument(format!(
            "supersample factor {fine} out of allowed range 1..={MAX_SUPERSAMPLE_FINE}"
        )));
    }
    let h = target.height();
    let w = target.width();
    let fine_h = h
        .checked_mul(fine)
        .ok_or_else(|| CardError::Render("supersampled height overflow".into()))?;
    let fine_w = w
        .checked_mul(fine)
        .ok_or_else(|| CardError::Render("supersampled width overflow".into()))?;
    shape.each_layer(fine_h, fine_w, fine, |layer| {
        blend_layer(target, &layer, paint);
    });
    Ok(())
}

/// Blends a layer on. A pixel of the picture is the average of the `fine` by `fine` ones in it.
fn blend_layer<T: PixelTarget>(target: &mut T, layer: &Layer, paint: &Paint) {
    let (area, fine) = (layer.area, paint.fine);
    let width = target.width();
    let scale = width as f64 / SCREEN[0] * fine as f64;
    // `Shape::each_layer` never hands over more than one row of the picture.
    let row = area.top / fine;
    let left = area.left / fine;
    let line_start = row * width + left;
    let span_cols = area.right.div_ceil(fine) - left;
    let mut pooled = if fine > 1 {
        vec![[0.0f32; 4]; span_cols]
    } else {
        Vec::new()
    };
    let mut pixels = Vec::with_capacity(area.width());
    let mut covers = Vec::with_capacity(area.width());
    let mut drawn = Vec::with_capacity(area.width());

    for down in area.top..area.bottom {
        pixels.clear();
        covers.clear();
        drawn.clear();
        for (pixel, column, cover) in paint.row_pixels(layer, down, scale) {
            pixels.push(pixel);
            covers.push((column / fine - left, cover));
        }
        paint.port.run(&pixels, &mut drawn);
        for (&(column, cover), light) in covers.iter().zip(&drawn) {
            let light = light.map(|value| value * cover);
            if fine == 1 {
                target.blend_at(line_start + column, light);
            } else {
                let sum = &mut pooled[column];
                for channel in 0..4 {
                    sum[channel] += light[channel];
                }
            }
        }
    }
    if fine > 1 {
        let cells = (fine * fine) as f32;
        for (col_offset, sum) in pooled.iter().enumerate() {
            target.blend_at(line_start + col_offset, sum.map(|value| value / cells));
        }
    }
}

/// The game's 8-bit target holds no more than white between two draws.
#[inline(always)]
fn blend_rgb(pixel: &mut [f32; 3], light: [f32; 4]) {
    let kept = 1.0 - light[3];
    for channel in 0..3 {
        pixel[channel] = (pixel[channel] * kept + light[channel]).min(1.0);
    }
}

/// Premultiplied RGBA blend: preserves both alpha-blended coverage (`light[3] > 0`)
/// and additive light (`light[3] == 0`, leaving `pixel[3]` unchanged).
#[inline(always)]
fn blend_rgba(pixel: &mut [f32; 4], light: [f32; 4]) {
    let kept = 1.0 - light[3];
    for channel in 0..3 {
        pixel[channel] = (pixel[channel] * kept + light[channel]).min(1.0);
    }
    pixel[3] = (1.0 - (1.0 - pixel[3]) * kept).clamp(0.0, 1.0);
}
