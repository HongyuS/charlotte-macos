// Charlotte for macOS — Animated Name Card Renderer
// Copyright (C) 2026 Charlotte for macOS contributors
// Derived from The-Steambird/charlotte (GPL-3.0-only)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, version 3 of the License.

//! Shader material parameters, keywords, streams, and texture slot lookup.

use std::collections::HashMap;
use std::sync::Arc;

use serde::Deserialize;

use crate::texture::Image;
use crate::{CardError, Result};

/// A material uniform value: either a scalar number or a numeric vector (e.g. RGBA or ST).
#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
pub enum MaterialValue {
    Scalar(f64),
    Array(Vec<f64>),
}

/// A shader's keywords, textures, and uniform values as stored in the display list,
/// alongside per-draw overrides, particle streams, clock time, and vertex color.
pub struct Material<'a> {
    pub keywords: &'a [String],
    pub textures: &'a [(&'a str, Arc<Image>)],
    pub base_values: &'a HashMap<String, MaterialValue>,
    pub override_values: Option<&'a HashMap<String, MaterialValue>>,
    /// What the particle renderer puts in TEXCOORD0's z and w and in TEXCOORD1 to 3.
    pub streams: Option<&'a HashMap<String, Vec<f64>>>,
    pub time: f64,
    pub color: [f32; 3],
}

impl<'a> Material<'a> {
    fn get_value(&self, name: &str) -> Option<&'a MaterialValue> {
        if let Some(ov) = self.override_values
            && let Some(v) = ov.get(name)
        {
            return Some(v);
        }
        self.base_values.get(name)
    }

    pub fn has(&self, keyword: &str) -> bool {
        self.keywords.iter().any(|k| k == keyword)
    }

    pub fn number(&self, name: &str) -> Result<f64> {
        match self.get_value(name) {
            Some(MaterialValue::Scalar(v)) => Ok(*v),
            Some(MaterialValue::Array(_)) => Err(CardError::Parse(format!(
                "material value '{name}' expected scalar, got array"
            ))),
            None => Err(CardError::Parse(format!("missing material value '{name}'"))),
        }
    }

    /// `_NoiseMaskTex` has no `UVSwitch` or `UVRandomToggle`.
    pub fn number_or_zero(&self, name: &str) -> Result<f64> {
        match self.get_value(name) {
            None => Ok(0.0),
            Some(MaterialValue::Scalar(v)) => Ok(*v),
            Some(MaterialValue::Array(_)) => Err(CardError::Parse(format!(
                "material value '{name}' expected scalar, got array"
            ))),
        }
    }

    pub fn single(&self, name: &str) -> Result<f32> {
        Ok(self.number(name)? as f32)
    }

    pub fn is_on(&self, name: &str) -> Result<bool> {
        Ok(self.number(name)? != 0.0)
    }

    /// Extracts a non-negative integer switch in `0..limit`.
    pub fn switch(&self, name: &str, limit: usize) -> Result<usize> {
        let raw = self.number(name)?;
        if !raw.is_finite() || raw < 0.0 || (raw as usize) >= limit {
            return Err(CardError::Parse(format!(
                "material switch '{name}' value {raw} out of range 0..{limit}"
            )));
        }
        Ok(raw as usize)
    }

    /// The first `COUNT` numbers of an array value.
    pub fn numbers<const COUNT: usize>(&self, name: &str) -> Result<[f64; COUNT]> {
        match self.get_value(name) {
            Some(MaterialValue::Array(arr)) => arr.first_chunk::<COUNT>().copied().ok_or_else(|| {
                CardError::Parse(format!(
                    "material value '{name}' has only {} numbers, need {COUNT}",
                    arr.len()
                ))
            }),
            Some(MaterialValue::Scalar(_)) => Err(CardError::Parse(format!(
                "material value '{name}' expected array, got scalar"
            ))),
            None => Err(CardError::Parse(format!("missing material value '{name}'"))),
        }
    }

    pub fn rgb(&self, name: &str) -> Result<[f32; 3]> {
        Ok(self.numbers::<3>(name)?.map(|value| value as f32))
    }

    pub fn alpha(&self, name: &str) -> Result<f64> {
        Ok(self.numbers::<4>(name)?[3])
    }

    pub fn stream<const COUNT: usize>(&self, name: &str) -> Result<[f64; COUNT]> {
        let streams = self
            .streams
            .ok_or_else(|| CardError::Parse(format!("missing particle streams for '{name}'")))?;
        let arr = streams
            .get(name)
            .ok_or_else(|| CardError::Parse(format!("missing particle stream '{name}'")))?;
        arr.first_chunk::<COUNT>().copied().ok_or_else(|| {
            CardError::Parse(format!(
                "particle stream '{name}' has only {} numbers, need {COUNT}",
                arr.len()
            ))
        })
    }

    pub fn stream_rgb(&self, name: &str) -> Result<[f32; 3]> {
        Ok(self.stream::<3>(name)?.map(|value| value as f32))
    }

    /// A texture slot, or `None` where the material leaves it empty.
    pub fn texture(&self, name: &str) -> Option<Arc<Image>> {
        self.textures
            .iter()
            .find(|(slot, _)| *slot == name)
            .map(|(_, img)| Arc::clone(img))
    }

    pub fn required_texture(&self, name: &str) -> Result<Arc<Image>> {
        self.texture(name)
            .ok_or_else(|| CardError::Parse(format!("missing required texture slot '{name}'")))
    }

    /// How far a texture has scrolled.
    pub fn scroll(&self, texture: &str) -> Result<[f64; 2]> {
        Ok([
            self.number(&format!("{texture}_Uspeed"))? * self.time,
            self.number(&format!("{texture}_Vspeed"))? * self.time,
        ])
    }
}
