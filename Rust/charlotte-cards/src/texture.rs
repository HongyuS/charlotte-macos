// Charlotte for macOS — Animated Name Card Renderer
// Copyright (C) 2026 Charlotte for macOS contributors
// Derived from The-Steambird/charlotte (GPL-3.0-only)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, version 3 of the License.

//! Texture storage, sRGB decoding LUT, wrap modes, and bilinear sampling.

use num_traits::{AsPrimitive, Float};

use crate::{CardError, Result};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Wrap {
    Repeat,
    Clamp,
    Mirror,
}

impl Wrap {
    pub fn from_name(name: &str) -> Result<Self> {
        match name {
            "repeat" => Ok(Self::Repeat),
            "clamp" => Ok(Self::Clamp),
            "mirror" => Ok(Self::Mirror),
            _ => Err(CardError::InvalidArgument(format!(
                "unknown wrap mode {name}"
            ))),
        }
    }

    /// Brings a texture coordinate into `[0, 1]`. A mirror reads backwards from 1 to 2.
    #[inline(always)]
    fn apply<F: Float>(self, position: F) -> F {
        let (zero, one) = (F::zero(), F::one());
        match self {
            Self::Repeat => position - position.floor(),
            Self::Clamp => position.max(zero).min(one),
            Self::Mirror => {
                let two = one + one;
                let rest = position - two * (position / two).floor();
                one - (rest - one).abs()
            }
        }
    }

    /// The two pixels either side of a position along an axis, and the share of the second.
    /// A mirror holds its edge texel like a clamp, as on a GPU.
    #[inline(always)]
    fn neighbors<F: Float + AsPrimitive<f32> + AsPrimitive<i32>>(
        self,
        position: F,
        size: usize,
    ) -> (usize, usize, f32) {
        let low = position.floor();
        let share: f32 = (position - low).as_();
        let low: i32 = low.as_();
        let last = size as i32 - 1;
        // `apply` leaves nothing further out than half a pixel; clamp defensively so
        // precision extremes or non-finite inputs can never index out of `0..size`.
        let (first, second) = if self == Self::Repeat {
            let first = if low < 0 { last } else { low.min(last) };
            let second = if low < 0 {
                0
            } else if low < last {
                low + 1
            } else {
                0
            };
            (first, second)
        } else {
            (
                low.clamp(0, last),
                low.saturating_add(1).clamp(0, last),
            )
        };
        (first as usize, second as usize, share)
    }
}

/// The four pixels round a place in a texture, and the shares of the right and the lower ones.
#[derive(Clone, Copy)]
pub struct Spot {
    corners: [usize; 4],
    across: f32,
    down: f32,
}

pub struct Image {
    pixels: Vec<[u8; 4]>,
    width: usize,
    height: usize,
    wraps: [Wrap; 2],
    /// What each byte stands for in a color channel and in alpha.
    color: [f32; 256],
    alpha: [f32; 256],
}

fn decoded(value: f32) -> f32 {
    if value <= 0.04045 {
        value / 12.92
    } else {
        ((value + 0.055) / 1.055).powf(2.4)
    }
}

impl Image {
    /// Constructs a texture image from C-contiguous RGBA8 pixels.
    pub fn new(
        pixels: Vec<[u8; 4]>,
        width: usize,
        height: usize,
        wraps: [Wrap; 2],
        linear: bool,
    ) -> Result<Self> {
        if width == 0 || height == 0 {
            return Err(CardError::InvalidArgument(
                "texture dimensions must be non-zero".into(),
            ));
        }
        let expected = width
            .checked_mul(height)
            .ok_or_else(|| CardError::InvalidArgument("texture dimensions overflow".into()))?;
        if pixels.len() != expected {
            return Err(CardError::InvalidArgument(format!(
                "texture pixel count mismatch: expected {expected}, got {}",
                pixels.len()
            )));
        }
        let alpha = std::array::from_fn(|byte| byte as f32 / 255.0);
        Ok(Self {
            pixels,
            width,
            height,
            wraps,
            color: if linear { alpha } else { alpha.map(decoded) },
            alpha,
        })
    }

    /// Finds texture coordinates that have v up.
    #[inline(always)]
    pub fn spot<F>(&self, u: F, v: F) -> Spot
    where
        F: Float + AsPrimitive<f32> + AsPrimitive<i32>,
        f32: AsPrimitive<F>,
    {
        let half: F = 0.5f32.as_();
        let (width, height): (F, F) = ((self.width as f32).as_(), (self.height as f32).as_());
        let x = self.wraps[0].apply(u) * width - half;
        let y = (F::one() - self.wraps[1].apply(v)) * height - half;
        let (left, right, across) = self.wraps[0].neighbors(x, self.width);
        let (top, bottom, down) = self.wraps[1].neighbors(y, self.height);
        let (top, bottom) = (top * self.width, bottom * self.width);
        Spot {
            corners: [top + left, top + right, bottom + left, bottom + right],
            across,
            down,
        }
    }

    #[inline(always)]
    pub fn read(&self, at: Spot, channel: usize) -> f32 {
        let levels = if channel == 3 {
            &self.alpha
        } else {
            &self.color
        };
        let [upper_left, upper_right, lower_left, lower_right] = at
            .corners
            .map(|corner| levels[self.pixels[corner][channel] as usize]);
        let upper = upper_left * (1.0 - at.across) + upper_right * at.across;
        let lower = lower_left * (1.0 - at.across) + lower_right * at.across;
        upper * (1.0 - at.down) + lower * at.down
    }

    #[inline(always)]
    pub fn read_rgb(&self, at: Spot) -> [f32; 3] {
        [self.read(at, 0), self.read(at, 1), self.read(at, 2)]
    }

    /// Reads all four channels at texture coordinates with v up.
    pub fn sample_rgba(&self, u: f32, v: f32) -> [f32; 4] {
        let at = self.spot(u, v);
        std::array::from_fn(|channel| self.read(at, channel))
    }
}
