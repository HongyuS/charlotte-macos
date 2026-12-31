// Charlotte for macOS — Animated Name Card Renderer
// Copyright (C) 2026 Charlotte for macOS contributors
// Derived from The-Steambird/charlotte (GPL-3.0-only)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, version 3 of the License.

//! Name-card JSON display list loader and frame renderer.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use serde::Deserialize;

use crate::geometry::{MeshData, SCREEN, Shape, corner_map, fill_rings, part_of_quad};
use crate::material::{Material, MaterialValue};
use crate::picture::{
    MAX_SUPERSAMPLE_FINE, Mask, Paint, PictureRgb, PictureRgba, PixelTarget, draw_onto,
};
use crate::shaders::{self, Pixel, Port};
use crate::starfield::Starfield;
use crate::text::{CardText, CardTextData, TextEffects};
use crate::textures::{Textures, area_weights, shrink, validate_asset_name};
use crate::{CardError, Result};

fn default_one() -> f64 {
    1.0
}

#[derive(Debug, Clone, Deserialize)]
pub struct CardSound {
    pub file: String,
    pub start: f64,
    pub gain: f64,
}

#[derive(Debug, Deserialize)]
struct RawMaterial {
    keywords: Vec<String>,
    textures: HashMap<String, String>,
    values: HashMap<String, MaterialValue>,
    #[serde(default)]
    mip: usize,
    #[serde(default)]
    mips: HashMap<String, usize>,
    sprites: Option<HashMap<String, (String, [f64; 4])>>,
}

#[derive(Debug, Deserialize)]
struct RawMesh {
    #[serde(default)]
    points: Vec<[f64; 2]>,
    faces: Vec<[usize; 3]>,
    coords: Vec<[f64; 2]>,
    face_coords: Vec<[usize; 3]>,
    alphas: Option<Vec<f64>>,
}

#[derive(Debug, Deserialize)]
struct RawMaskSlice {
    rect: [f64; 4],
    sprite: [f64; 4],
}

#[derive(Debug, Deserialize)]
struct RawMask {
    texture: String,
    corners: [[f64; 2]; 3],
    #[serde(default = "default_one")]
    fill: f64,
    slice: Option<RawMaskSlice>,
}

#[derive(Debug, Deserialize)]
struct RawDraw {
    port: String,
    material: String,
    time: f64,
    color: [f32; 3],
    alpha: f32,
    corners: Option<Vec<[f64; 2]>>,
    mesh: Option<String>,
    matrix: Option<[[f64; 3]; 2]>,
    points: Option<Vec<[f64; 2]>>,
    tile: Option<[f32; 4]>,
    values: Option<HashMap<String, MaterialValue>>,
    streams: Option<HashMap<String, Vec<f64>>>,
    smooth_mask: Option<RawMask>,
    #[serde(default)]
    drawn_at: f64,
}

#[derive(Debug, Deserialize)]
struct RawBandRegion {
    rings: Vec<Vec<f64>>,
    strength: f32,
}

#[derive(Debug, Deserialize)]
struct RawStarfield {
    material: String,
    clock: f64,
    color: [f32; 3],
    unset: HashMap<String, f32>,
    camera: f64,
}

#[derive(Debug, Deserialize)]
struct RawBands {
    regions: Vec<RawBandRegion>,
    starfield: RawStarfield,
}

#[derive(Debug, Deserialize)]
#[serde(untagged)]
enum RawStep {
    Shade { shade: Vec<RawDraw> },
    Bands { bands: RawBands },
    Ass { #[allow(dead_code)] ass: serde_json::Value },
}

#[derive(Debug, Deserialize)]
struct RawCardFile {
    first: u32,
    frames: Vec<Vec<RawStep>>,
    sound: Option<CardSound>,
    clamped: Vec<String>,
    linear: Vec<String>,
    #[serde(default)]
    wraps: HashMap<String, [String; 2]>,
    materials: HashMap<String, RawMaterial>,
    #[serde(default)]
    meshes: HashMap<String, RawMesh>,
    card: CardTextData,
    effects: HashMap<String, TextEffects>,
}

/// Resolves a cutscene stem to its shared card JSON stem (`_Boy`/`_Girl` stripped).
pub fn shared_card_stem(stem: &str) -> &str {
    let s = stem.strip_suffix("_Boy").unwrap_or(stem);
    s.strip_suffix("_Girl").unwrap_or(s)
}

/// Pair of libass text burns over black and over white (`width * height` RGB pixels each).
pub type TextBurns<'a> = (&'a [[f32; 3]], &'a [[f32; 3]]);

/// Evaluates a single shader port at coordinates `(u, v)` (helper for unit & parity tests).
pub struct ShaderEvalQuery<'a> {
    pub port_name: &'a str,
    pub material_name: &'a str,
    pub time: f64,
    pub color: [f32; 3],
    pub streams: Option<&'a HashMap<String, Vec<f64>>>,
    pub u: f32,
    pub v: f32,
    pub alpha: f32,
}

/// Loaded animated name card ready for concurrent frame rendering and ASS text generation.
pub struct Card {
    first: u32,
    frames: Vec<Vec<RawStep>>,
    sound: Option<CardSound>,
    materials: HashMap<String, RawMaterial>,
    meshes: HashMap<String, MeshData>,
    textures: Textures,
    text: CardText,
}

impl Card {
    /// Opens `<data_dir>/<shared_stem>.json` and prepares texture & mesh lookup tables.
    pub fn open(data_dir: &Path, stem: &str) -> Result<Self> {
        let shared = shared_card_stem(stem);
        validate_asset_name(shared, "card stem")?;
        let json_path = data_dir.join(format!("{shared}.json"));
        let bytes = fs::read(&json_path).map_err(|e| {
            if e.kind() == std::io::ErrorKind::NotFound {
                CardError::NotFound(format!("card display list not found: {}", json_path.display()))
            } else {
                CardError::Io(format!("failed to read {}: {e}", json_path.display()))
            }
        })?;
        let raw: RawCardFile = serde_json::from_slice(&bytes).map_err(|e| {
            CardError::Parse(format!("failed to parse {}: {e}", json_path.display()))
        })?;

        if let Some(sound) = &raw.sound {
            validate_asset_name(&sound.file, "sound")?;
        }

        let textures = Textures::new(
            data_dir.join("textures"),
            &raw.clamped,
            &raw.linear,
            &raw.wraps,
        )?;

        let mut meshes = HashMap::with_capacity(raw.meshes.len());
        for (name, rm) in raw.meshes {
            let mesh = MeshData::new(
                rm.points,
                rm.faces,
                &rm.coords,
                &rm.face_coords,
                rm.alphas.as_deref(),
            )?;
            meshes.insert(name, mesh);
        }

        let text = CardText::new(raw.card, raw.effects)?;

        Ok(Self {
            first: raw.first,
            frames: raw.frames,
            sound: raw.sound,
            materials: raw.materials,
            meshes,
            textures,
            text,
        })
    }

    pub fn first_frame(&self) -> u32 {
        self.first
    }

    pub fn frame_count(&self) -> usize {
        self.frames.len()
    }

    pub fn last_frame(&self) -> u32 {
        if self.frames.is_empty() {
            self.first
        } else {
            self.first.saturating_add(self.frames.len() as u32 - 1)
        }
    }

    pub fn sound(&self) -> Option<&CardSound> {
        self.sound.as_ref()
    }

    pub fn text(&self) -> &CardText {
        &self.text
    }

    pub fn sound_path(&self, data_dir: &Path) -> Option<PathBuf> {
        self.sound
            .as_ref()
            .map(|s| data_dir.join("sounds").join(&s.file))
    }

    pub fn script(&self, language: &str) -> Result<String> {
        self.text.script(language)
    }

    /// Evaluates a single shader port at coordinates `(u, v)` (helper for unit & parity tests).
    pub fn eval_shader_pixel(&self, query: &ShaderEvalQuery<'_>) -> Result<[f32; 4]> {
        let material = self.materials.get(query.material_name).ok_or_else(|| {
            CardError::Parse(format!("unknown material '{}'", query.material_name))
        })?;
        let resolved_tex = self.resolve_material_textures(material, None)?;
        let tex_refs: Vec<(&str, Arc<crate::texture::Image>)> = resolved_tex
            .iter()
            .map(|(k, v)| (k.as_str(), Arc::clone(v)))
            .collect();
        let mat = Material {
            keywords: &material.keywords,
            textures: &tex_refs,
            base_values: &material.values,
            override_values: None,
            streams: query.streams,
            time: query.time,
            color: query.color,
        };
        let port = shaders::build_port(query.port_name, &mat)?;
        Ok(port.pixel(&Pixel {
            u: query.u,
            v: query.v,
            alpha: query.alpha,
            screen: [0.0, 0.0],
        }))
    }

    /// Evaluates the starfield shader for a frame containing a `bands` step (helper for parity tests).
    pub fn eval_starfield_box(
        &self,
        frame_index: usize,
        clock_override: Option<f64>,
        height: usize,
        width: usize,
        box_bounds: (usize, usize, usize, usize),
    ) -> Result<Vec<[f32; 3]>> {
        let steps = self.frames.get(frame_index).ok_or_else(|| {
            CardError::FrameOutOfRange(format!(
                "frame {frame_index} out of range 0..{}",
                self.frames.len()
            ))
        })?;
        let sf = steps
            .iter()
            .find_map(|step| match step {
                RawStep::Bands { bands } => Some(&bands.starfield),
                _ => None,
            })
            .ok_or_else(|| CardError::InvalidArgument("frame contains no starfield bands".into()))?;
        self.starfield_box(sf, clock_override, height, width, box_bounds)
    }

    /// Composites card frame `frame_index` directly onto an RGB `f32` picture in place,
    /// matching `cards/card.py::Card.draw` and `cards/bake.py` bit-for-bit.
    pub fn composite_rgb(
        &self,
        frame_index: usize,
        language: &str,
        width: usize,
        height: usize,
        picture: &mut [[f32; 3]],
        burns: Option<TextBurns<'_>>,
    ) -> Result<()> {
        if width == 0 || height == 0 {
            return Err(CardError::InvalidArgument(format!(
                "frame dimensions must be non-zero, got {width}x{height}"
            )));
        }
        let expected = width
            .checked_mul(height)
            .ok_or_else(|| CardError::InvalidArgument("frame dimensions overflow".into()))?;
        if picture.len() != expected {
            return Err(CardError::BufferTooSmall(format!(
                "RGB buffer length {} != {}",
                picture.len(),
                expected
            )));
        }
        if let Some((black, white)) = burns
            && (black.len() != expected || white.len() != expected)
        {
            return Err(CardError::BufferTooSmall(
                "burn buffer length does not match frame size".into(),
            ));
        }

        let steps = self.frames.get(frame_index).ok_or_else(|| {
            CardError::FrameOutOfRange(format!(
                "frame {frame_index} out of range 0..{}",
                self.frames.len()
            ))
        })?;

        // Match `card.py`: clip limited-range excursions before drawing.
        for px in picture.iter_mut() {
            for val in px.iter_mut() {
                *val = val.clamp(0.0, 1.0);
            }
        }

        for step in steps {
            match step {
                RawStep::Ass { .. } => {
                    if let Some((black, white)) = burns {
                        for ((px, b), w) in picture.iter_mut().zip(black).zip(white) {
                            for ch in 0..3 {
                                px[ch] = px[ch] * (w[ch] - b[ch]) + b[ch];
                            }
                        }
                    }
                }
                RawStep::Shade { shade } => {
                    let mut target = PictureRgb {
                        pixels: picture,
                        height,
                        width,
                    };
                    self.shade_onto(&mut target, shade, language)?;
                }
                RawStep::Bands { bands } => {
                    self.bands_rgb(picture, width, height, bands)?;
                }
            }
        }

        Ok(())
    }

    /// Renders card frame `frame_index` into a premultiplied RGBA `f32` overlay buffer
    /// (cleared to zero before drawing; `"ass"` steps are skipped).
    pub fn render_rgba(
        &self,
        frame_index: usize,
        language: &str,
        width: usize,
        height: usize,
        out_rgba: &mut [[f32; 4]],
    ) -> Result<()> {
        if width == 0 || height == 0 {
            return Err(CardError::InvalidArgument(format!(
                "frame dimensions must be non-zero, got {width}x{height}"
            )));
        }
        let expected = width
            .checked_mul(height)
            .ok_or_else(|| CardError::InvalidArgument("frame dimensions overflow".into()))?;
        if out_rgba.len() != expected {
            return Err(CardError::BufferTooSmall(format!(
                "RGBA buffer length {} != {}",
                out_rgba.len(),
                expected
            )));
        }
        let steps = self.frames.get(frame_index).ok_or_else(|| {
            CardError::FrameOutOfRange(format!(
                "frame {frame_index} out of range 0..{}",
                self.frames.len()
            ))
        })?;

        out_rgba.fill([0.0, 0.0, 0.0, 0.0]);

        for step in steps {
            match step {
                RawStep::Ass { .. } => {
                    // Text is generated separately via `script()` and rendered by libass.
                }
                RawStep::Shade { shade } => {
                    let mut target = PictureRgba {
                        pixels: out_rgba,
                        height,
                        width,
                    };
                    self.shade_onto(&mut target, shade, language)?;
                }
                RawStep::Bands { bands } => {
                    self.bands_rgba(out_rgba, width, height, bands)?;
                }
            }
        }

        Ok(())
    }

    fn shade_onto<T: PixelTarget>(
        &self,
        target: &mut T,
        draws: &[RawDraw],
        language: &str,
    ) -> Result<()> {
        let height = target.height();
        let width = target.width();
        for draw in draws {
            let material = self.materials.get(&draw.material).ok_or_else(|| {
                CardError::Parse(format!("unknown material '{}'", draw.material))
            })?;

            // Localized sprite substitution (e.g. Metatron per-language titles).
            let (sprite_override, localized_corners): (Option<&str>, Option<Vec<[f64; 2]>>) =
                if let Some(sprites) = &material.sprites {
                    let (name, part) = sprites.get(language).ok_or_else(|| {
                        CardError::InvalidArgument(format!(
                            "missing localized sprite for language '{language}' in material '{}'",
                            draw.material
                        ))
                    })?;
                    let base_corners = draw.corners.as_deref().ok_or_else(|| {
                        CardError::Parse("localized sprite draw missing corners".into())
                    })?;
                    (Some(name.as_str()), Some(part_of_quad(base_corners, *part)?))
                } else {
                    (None, None)
                };

            if !draw.drawn_at.is_finite() || draw.drawn_at < 0.0 {
                return Err(CardError::Parse(format!(
                    "invalid draw.drawn_at value {}",
                    draw.drawn_at
                )));
            }
            let fine_f = (draw.drawn_at / height as f64).round_ties_even();
            if !fine_f.is_finite() || fine_f > MAX_SUPERSAMPLE_FINE as f64 {
                return Err(CardError::Render(format!(
                    "supersample factor {fine_f} exceeds maximum {MAX_SUPERSAMPLE_FINE}"
                )));
            }
            let fine = (fine_f as isize).max(1) as usize;
            let scale = (width as f64 / SCREEN[0]) * (fine as f64);
            let tile = draw.tile.unwrap_or([0.0, 0.0, 1.0, 1.0]);
            let mask = match &draw.smooth_mask {
                Some(raw_mask) => Some(self.build_mask(raw_mask, scale)?),
                None => None,
            };
            let port = self.build_shader(draw, material, sprite_override)?;
            let shape = self.build_shape(draw, localized_corners.as_deref(), scale)?;

            let paint = Paint {
                port: &*port,
                alpha: draw.alpha,
                tile,
                fine,
                mask: mask.as_ref(),
            };
            draw_onto(target, &shape, &paint)?;
        }
        Ok(())
    }

    fn resolve_material_textures(
        &self,
        material: &RawMaterial,
        sprite_override: Option<&str>,
    ) -> Result<Vec<(String, Arc<crate::texture::Image>)>> {
        let mut resolved = Vec::with_capacity(material.textures.len() + usize::from(sprite_override.is_some()));
        let mut has_main = false;
        for (slot, name) in &material.textures {
            let effective_name = if slot == "_MainTex"
                && let Some(ov) = sprite_override
            {
                has_main = true;
                ov
            } else {
                name.as_str()
            };
            let level = material
                .mips
                .get(effective_name)
                .copied()
                .unwrap_or(material.mip);
            let img = self.textures.get(effective_name, level)?;
            resolved.push((slot.clone(), img));
        }
        if let Some(ov) = sprite_override
            && !has_main
        {
            let level = material.mips.get(ov).copied().unwrap_or(material.mip);
            let img = self.textures.get(ov, level)?;
            resolved.push(("_MainTex".to_owned(), img));
        }
        Ok(resolved)
    }

    fn build_shader(
        &self,
        draw: &RawDraw,
        material: &RawMaterial,
        sprite_override: Option<&str>,
    ) -> Result<Box<dyn Port>> {
        let resolved_tex = self.resolve_material_textures(material, sprite_override)?;
        let tex_refs: Vec<(&str, Arc<crate::texture::Image>)> = resolved_tex
            .iter()
            .map(|(k, v)| (k.as_str(), Arc::clone(v)))
            .collect();
        let mat = Material {
            keywords: &material.keywords,
            textures: &tex_refs,
            base_values: &material.values,
            override_values: draw.values.as_ref(),
            streams: draw.streams.as_ref(),
            time: draw.time,
            color: draw.color,
        };
        shaders::build_port(&draw.port, &mat)
    }

    fn build_shape(
        &self,
        draw: &RawDraw,
        localized_corners: Option<&[[f64; 2]]>,
        scale: f64,
    ) -> Result<Shape> {
        if let Some(mesh_name) = &draw.mesh {
            let mesh = self
                .meshes
                .get(mesh_name)
                .ok_or_else(|| CardError::Parse(format!("unknown mesh '{mesh_name}'")))?;
            let matrix = draw.matrix.ok_or_else(|| {
                CardError::Parse(format!("mesh draw '{mesh_name}' missing matrix"))
            })?;
            mesh.shape(matrix, scale, draw.points.as_deref())
        } else {
            let corners = localized_corners
                .or(draw.corners.as_deref())
                .ok_or_else(|| CardError::Parse("quad draw missing corners".into()))?;
            Shape::quad(corners, scale)
        }
    }

    fn build_mask(&self, raw: &RawMask, scale: f64) -> Result<Mask> {
        let scaled = raw.corners.map(|[x, y]| [x * scale, y * scale]);
        let map = corner_map(scaled)?;
        let slices = raw.slice.as_ref().map(|s| (s.rect, s.sprite));
        let image = self.textures.get(&raw.texture, 0)?;
        Ok(Mask::new(image, map, raw.fill, slices))
    }

    fn bands_rgb(
        &self,
        picture: &mut [[f32; 3]],
        width: usize,
        height: usize,
        bands: &RawBands,
    ) -> Result<()> {
        let scale = width as f64 / SCREEN[0];
        for region in &bands.regions {
            let Some((y0, y1, x0, x1, cover)) =
                compute_region_cover(&region.rings, region.strength, width, height, scale)
            else {
                continue;
            };
            let field = self.starfield_box(&bands.starfield, None, height, width, (y0, y1, x0, x1))?;
            let box_w = x1 - x0;
            for dy in 0..(y1 - y0) {
                let row = y0 + dy;
                for dx in 0..box_w {
                    let col = x0 + dx;
                    let inside = cover[row * width + col];
                    if inside == 0.0 {
                        continue;
                    }
                    let fpx = field[dy * box_w + dx];
                    let dst = &mut picture[row * width + col];
                    let inv = 1.0 - inside;
                    for ch in 0..3 {
                        dst[ch] = dst[ch] * inv + fpx[ch] * inside;
                    }
                }
            }
        }
        Ok(())
    }

    fn bands_rgba(
        &self,
        picture: &mut [[f32; 4]],
        width: usize,
        height: usize,
        bands: &RawBands,
    ) -> Result<()> {
        let scale = width as f64 / SCREEN[0];
        for region in &bands.regions {
            let Some((y0, y1, x0, x1, cover)) =
                compute_region_cover(&region.rings, region.strength, width, height, scale)
            else {
                continue;
            };
            let field = self.starfield_box(&bands.starfield, None, height, width, (y0, y1, x0, x1))?;
            let box_w = x1 - x0;
            for dy in 0..(y1 - y0) {
                let row = y0 + dy;
                for dx in 0..box_w {
                    let col = x0 + dx;
                    let inside = cover[row * width + col];
                    if inside == 0.0 {
                        continue;
                    }
                    let fpx = field[dy * box_w + dx];
                    let dst = &mut picture[row * width + col];
                    let inv = 1.0 - inside;
                    for ch in 0..3 {
                        dst[ch] = dst[ch] * inv + fpx[ch] * inside;
                    }
                    dst[3] = (1.0 - (1.0 - dst[3]) * inv).clamp(0.0, 1.0);
                }
            }
        }
        Ok(())
    }

    fn starfield_box(
        &self,
        sf: &RawStarfield,
        clock_override: Option<f64>,
        height: usize,
        width: usize,
        box_bounds: (usize, usize, usize, usize),
    ) -> Result<Vec<[f32; 3]>> {
        let tall_screen = (SCREEN[1] as usize).max(height);
        let wide_screen = (SCREEN[0] as usize).max(width);
        let (y0, y1, x0, x1) = box_bounds;
        let rows = area_weights(tall_screen, height, y0, y1);
        let columns = area_weights(wide_screen, width, x0, x1);

        let in_w = columns.max_index + 1;
        let in_h = rows.max_index + 1;
        let xs: Vec<f64> = (0..in_w)
            .map(|i| ((columns.origin + i) as f64 + 0.5) / wide_screen as f64)
            .collect();
        let ys: Vec<f64> = (0..in_h)
            .map(|i| 1.0 - ((rows.origin + i) as f64 + 0.5) / tall_screen as f64)
            .collect();

        let material = self.materials.get(&sf.material).ok_or_else(|| {
            CardError::Parse(format!("unknown starfield material '{}'", sf.material))
        })?;
        let mut resolved_tex = Vec::with_capacity(material.textures.len());
        for (slot, name) in &material.textures {
            resolved_tex.push((slot.as_str(), self.textures.get(name, 0)?));
        }
        let mat = Material {
            keywords: &[],
            textures: &resolved_tex,
            base_values: &material.values,
            override_values: None,
            streams: None,
            time: clock_override.unwrap_or(sf.clock),
            color: sf.color,
        };
        let field = Starfield::new(&mat, &sf.unset, sf.camera)?;

        let mut light = Vec::with_capacity(in_h * in_w);
        for &down in &ys {
            for &across in &xs {
                light.push(field.light(across, down));
            }
        }
        Ok(shrink(&light, in_w, &rows, &columns))
    }
}

fn compute_region_cover(
    rings: &[Vec<f64>],
    strength: f32,
    width: usize,
    height: usize,
    scale: f64,
) -> Option<(usize, usize, usize, usize, Vec<f32>)> {
    if strength <= 0.0 {
        return None;
    }
    let mut cover = fill_rings(rings, width, height, scale);
    let mut y0 = usize::MAX;
    let mut y1 = 0usize;
    let mut x0 = usize::MAX;
    let mut x1 = 0usize;
    for y in 0..height {
        let row_start = y * width;
        for x in 0..width {
            let v = cover[row_start + x] * strength;
            cover[row_start + x] = v;
            if v != 0.0 {
                if y < y0 {
                    y0 = y;
                }
                if y + 1 > y1 {
                    y1 = y + 1;
                }
                if x < x0 {
                    x0 = x;
                }
                if x + 1 > x1 {
                    x1 = x + 1;
                }
            }
        }
    }
    (y0 < y1 && x0 < x1).then_some((y0, y1, x0, x1, cover))
}
