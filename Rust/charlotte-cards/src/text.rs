// Charlotte for macOS — Animated Name Card Renderer
// Copyright (C) 2026 Charlotte for macOS contributors
// Derived from The-Steambird/charlotte (GPL-3.0-only)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, version 3 of the License.

//! Unity Hermite animation curve evaluator and 10-layer Shadow+Outline ASS script generator.

use std::collections::HashMap;
use std::fmt::Write as _;

use serde::Deserialize;

use crate::geometry::invert_3x3;
use crate::{CardError, Result};

pub const FPS: f64 = 30.0;

/// libass reads `\blur` in pixels of the layout size in `BURN_HEADER`.
pub const BLUR_PER_SCRIPT: f64 = 1080.0 / 288.0;

/// libass views an event's `\frx` and `\fry` from `20000/64` of those pixels in front of `\org`.
pub const CAMERA: f64 = 20000.0 / 64.0 / BLUR_PER_SCRIPT;

/// ASS v4+ script header used to burn card text via libass.
pub const BURN_HEADER: &str = concat!(
    "[Script Info]\nScriptType: v4.00+\nScaledBorderAndShadow: yes\nWrapStyle: 2\nKerning: no\n",
    "YCbCr Matrix: None\nLayoutResX: 1920\nLayoutResY: 1080\nPlayResX: 512\nPlayResY: 288\n\n",
    "[V4+ Styles]\n",
    "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, ",
    "Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, ",
    "Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n",
    "Style: Card,{font},20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,7,",
    "0,0,0,1\n\n",
    "[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n"
);

/// Returns the official Genshin font family name for a subtitle language code.
pub fn game_font_family(language: &str) -> &'static str {
    if language == "JP" {
        "SDK_JP_Web"
    } else {
        "SDK_SC_Web"
    }
}

/// One Unity AnimationCurve keyframe: `(time, value, in_slope, out_slope)`.
/// A `None` slope represents an infinite step slope (constant hold from left keyframe).
#[derive(Debug, Clone, Deserialize)]
pub struct Keyframe(pub f64, pub f64, pub Option<f64>, pub Option<f64>);

#[derive(Debug, Clone, Deserialize)]
pub struct EffectLayer {
    pub color: String,
    pub alpha: f64,
    pub distance: [f64; 2],
}

#[derive(Debug, Clone, Deserialize)]
pub struct TextEffects {
    pub outline: EffectLayer,
    pub shadow: EffectLayer,
}

#[derive(Debug, Clone, Deserialize)]
pub struct CardCurves {
    pub content: Vec<Keyframe>,
    pub alpha: HashMap<String, Vec<Keyframe>>,
    pub x: HashMap<String, Vec<Keyframe>>,
    #[serde(default)]
    pub outline: HashMap<String, Vec<Keyframe>>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct TextLine {
    pub effects: String,
    pub element: String,
    pub mover: String,
    pub rest: [f64; 2],
    pub ink: [f64; 2],
    pub ink_per_shear: f64,
    pub size: f64,
    pub scale: f64,
    pub slant: f64,
    pub italic: bool,
    pub widen: f64,
    pub text: String,
    pub spacing: Option<Vec<f64>>,
}

#[derive(Debug, Clone, Deserialize)]
pub struct CardTextData {
    pub placement: [[f64; 3]; 3],
    pub show: f64,
    pub hide: f64,
    pub lead: f64,
    pub fit_at: f64,
    pub text_blur: f64,
    pub curves: CardCurves,
    pub languages: HashMap<String, Vec<TextLine>>,
}

/// Evaluates a Unity Hermite animation curve at clip time `t`.
pub fn evaluate_curve(keys: &[Keyframe], t: f64) -> Result<f64> {
    if keys.is_empty() {
        return Err(CardError::Parse("empty animation curve".into()));
    }
    if t <= keys[0].0 {
        return Ok(keys[0].1);
    }
    let last = keys.len() - 1;
    if t >= keys[last].0 {
        return Ok(keys[last].1);
    }
    let mut right = 1usize;
    while keys[right].0 < t {
        right += 1;
    }
    let Keyframe(t0, v0, _, m0) = keys[right - 1];
    let Keyframe(t1, v1, m1, _) = keys[right];
    // A null slope is infinite, and Unity holds the left value across such a segment.
    let (Some(m0), Some(m1)) = (m0, m1) else {
        return Ok(v0);
    };
    let dt = t1 - t0;
    let s = (t - t0) / dt;
    let s2 = s * s;
    let s3 = s2 * s;
    Ok((2.0 * s3 - 3.0 * s2 + 1.0) * v0
        + (s3 - 2.0 * s2 + s) * dt * m0
        + (-2.0 * s3 + 3.0 * s2) * v1
        + (s3 - s2) * dt * m1)
}

/// Exact decimal round-half-to-even matching Python's `round(value, decimals)`.
fn round_decimals(value: f64, decimals: usize) -> f64 {
    if !value.is_finite() {
        return value;
    }
    let formatted = format!("{value:.decimals$}");
    formatted.parse::<f64>().unwrap_or(value)
}

/// Counter-clockwise 2D rotation matrix on screen (where y points down).
fn rotation(degrees: f64) -> [[f64; 2]; 2] {
    let rad = degrees.to_radians();
    let (s, c) = rad.sin_cos();
    [[c, s], [-s, c]]
}

fn mat2_mul(a: [[f64; 2]; 2], b: [[f64; 2]; 2]) -> [[f64; 2]; 2] {
    [
        [
            a[0][0] * b[0][0] + a[0][1] * b[1][0],
            a[0][0] * b[0][1] + a[0][1] * b[1][1],
        ],
        [
            a[1][0] * b[0][0] + a[1][1] * b[1][0],
            a[1][0] * b[0][1] + a[1][1] * b[1][1],
        ],
    ]
}

fn mat3_mul(a: [[f64; 3]; 3], b: [[f64; 3]; 3]) -> [[f64; 3]; 3] {
    let mut out = [[0.0f64; 3]; 3];
    for i in 0..3 {
        for j in 0..3 {
            out[i][j] = a[i][0] * b[0][j] + a[i][1] * b[1][j] + a[i][2] * b[2][j];
        }
    }
    out
}

/// Decomposes a 2x2 map into `(\frz, x_scale, y_scale, \fax)`.
/// libass shears, then scales, then turns.
fn decompose(matrix: [[f64; 2]; 2]) -> (f64, f64, f64, f64) {
    let angle = (-matrix[1][0]).atan2(matrix[0][0]).to_degrees();
    let upper = mat2_mul(rotation(-angle), matrix);
    (angle, upper[0][0], upper[1][1], upper[0][1] / upper[0][0])
}

fn text_shape(line: &TextLine, flat: [[f64; 2]; 2]) -> (f64, f64, f64, f64) {
    let mut shear = line.slant;
    if line.italic {
        // Unity slants a font that has no italic face by FreeType's 0.2126.
        shear += 0.2126;
    }
    decompose(mat2_mul(flat, [[1.0, -shear], [0.0, 1.0]]))
}

fn text_tags(line: &TextLine, across: f64, down: f64, lean: f64, blur: f64) -> String {
    // `\fs` sizes a font by ascent + descent; in both game fonts em is 1000/1217 of it.
    let size = line.size * line.scale / (1000.0 / 1217.0) * down;
    let stretch = if (across / down - 1.0).abs() > 5e-6 {
        format!("\\fscx{:.3}", 100.0 * across / down)
    } else {
        String::new()
    };
    format!(
        "\\fs{:.3}{stretch}\\fax{:.4}\\bord0\\shad0\\blur{:.3}",
        size,
        lean,
        blur * BLUR_PER_SCRIPT
    )
}

fn spaced(text: &str, gaps: &[f64], per_unit: f64) -> Result<String> {
    let char_count = text.chars().count();
    if gaps.len() + 1 != char_count {
        return Err(CardError::Parse(format!(
            "text spacing length mismatch: {} chars vs {} gaps",
            char_count,
            gaps.len()
        )));
    }
    let mut out = String::with_capacity(text.len() * 2);
    let mut current = 0.0f64;
    for (ch, gap) in text.chars().zip(gaps.iter().copied().chain(std::iter::once(0.0))) {
        if gap != current {
            let _ = write!(out, "{{\\fsp{:.4}}}", gap * per_unit);
            current = gap;
        }
        out.push(ch);
    }
    Ok(out)
}

fn tilt_tags(frx: f64, fry: f64) -> String {
    if frx.abs() > 5e-4 || fry.abs() > 5e-4 {
        format!("\\frx{frx:.3}\\fry{fry:.3}")
    } else {
        String::new()
    }
}

fn ass_alpha(alpha: f64) -> String {
    let byte = (255.0 * (1.0 - alpha)).round_ties_even() as i64;
    format!("&H{:02X}&", byte.clamp(0, 255))
}

/// The event boundary ahead of a frame, in the middle of the frame before it (ms).
pub fn boundary_ms(frame: i64) -> i64 {
    (((frame as f64 - 0.5) / FPS * 100.0).round_ties_even() as i64) * 10
}

pub fn timestamp(frame: i64) -> String {
    let total_cs = boundary_ms(frame).div_euclid(10);
    let minutes_total = total_cs.div_euclid(6000);
    let centiseconds = total_cs.rem_euclid(6000);
    let hours = minutes_total.div_euclid(60);
    let minutes = minutes_total.rem_euclid(60);
    format!(
        "{hours}:{minutes:02}:{:02}.{:02}",
        centiseconds / 100,
        centiseconds % 100
    )
}

fn event(layer: usize, start: i64, end: i64, text: &str) -> String {
    format!(
        "Dialogue: {layer},{},{},Card,,0,0,0,,{text}",
        timestamp(start),
        timestamp(end)
    )
}

struct TextCopy<'a> {
    x: f64,
    y: f64,
    color: &'a str,
    alpha: f64,
    layer: usize,
    outlined: bool,
}

fn text_copies(effects: &TextEffects) -> [TextCopy<'_>; 10] {
    let outline = &effects.outline;
    let shadow = &effects.shadow;
    let [dx, dy] = outline.distance;
    let [sx, sy] = shadow.distance;
    let sc = shadow.color.as_str();
    let sa = shadow.alpha;
    let oc = outline.color.as_str();
    [
        TextCopy { x: dx + sx, y: dy + sy, color: sc, alpha: sa, layer: 0, outlined: true },
        TextCopy { x: dx + sx, y: -dy + sy, color: sc, alpha: sa, layer: 0, outlined: true },
        TextCopy { x: -dx + sx, y: dy + sy, color: sc, alpha: sa, layer: 0, outlined: true },
        TextCopy { x: -dx + sx, y: -dy + sy, color: sc, alpha: sa, layer: 0, outlined: true },
        TextCopy { x: sx, y: sy, color: sc, alpha: sa, layer: 0, outlined: false },
        TextCopy { x: dx, y: dy, color: oc, alpha: 1.0, layer: 1, outlined: true },
        TextCopy { x: dx, y: -dy, color: oc, alpha: 1.0, layer: 1, outlined: true },
        TextCopy { x: -dx, y: dy, color: oc, alpha: 1.0, layer: 1, outlined: true },
        TextCopy { x: -dx, y: -dy, color: oc, alpha: 1.0, layer: 1, outlined: true },
        TextCopy { x: 0.0, y: 0.0, color: "&HFFFFFF&", alpha: 1.0, layer: 2, outlined: false },
    ]
}

struct PlacementFrame {
    org: (f64, f64),
    frx: f64,
    fry: f64,
    flat: [[f64; 2]; 2],
}

struct TextSpan {
    start: i64,
    end: i64,
    alpha: f64,
    offset: f64,
    outline_alpha: f64,
}

/// Card space on screen, and the per-point perspective tilt for ASS `\org`/`\frx`/`\fry`.
struct Placement {
    matrix: [[f64; 3]; 3],
}

impl Placement {
    fn new(matrix: [[f64; 3]; 3]) -> Self {
        let s = 288.0 / 1440.0;
        let to_script = [[s, 0.0, 0.0], [0.0, s, 0.0], [0.0, 0.0, 1.0]];
        let flip_y = [[1.0, 0.0, 0.0], [0.0, -1.0, 0.0], [0.0, 0.0, 1.0]];
        Self {
            matrix: mat3_mul(mat3_mul(to_script, matrix), flip_y),
        }
    }

    fn frame(&self, x: f64, y: f64) -> Result<PlacementFrame> {
        let shift = [[1.0, 0.0, x], [0.0, 1.0, -y], [0.0, 0.0, 1.0]];
        let mut around = mat3_mul(self.matrix, shift);
        let denom = around[2][2];
        if denom == 0.0 || !denom.is_finite() {
            return Err(CardError::Render("singular text placement matrix".into()));
        }
        for row in &mut around {
            for val in row {
                *val /= denom;
            }
        }
        let org = (around[0][2], around[1][2]);
        let camera = [[CAMERA, 0.0, org.0], [0.0, CAMERA, org.1], [0.0, 0.0, 1.0]];
        let inv_cam = invert_3x3(camera)?;
        let prod = mat3_mul(inv_cam, around);
        // First two columns multiplied by CAMERA.
        let axes: [[f64; 2]; 3] = [
            [CAMERA * prod[0][0], CAMERA * prod[0][1]],
            [CAMERA * prod[1][0], CAMERA * prod[1][1]],
            [CAMERA * prod[2][0], CAMERA * prod[2][1]],
        ];

        // Cross product of column 0 and column 1.
        let c0 = [axes[0][0], axes[1][0], axes[2][0]];
        let c1 = [axes[0][1], axes[1][1], axes[2][1]];
        let mut normal = [
            c0[1] * c1[2] - c0[2] * c1[1],
            c0[2] * c1[0] - c0[0] * c1[2],
            c0[0] * c1[1] - c0[1] * c1[0],
        ];
        let norm = (normal[0] * normal[0] + normal[1] * normal[1] + normal[2] * normal[2]).sqrt();
        if norm == 0.0 || !norm.is_finite() {
            return Err(CardError::Render("degenerate text plane normal".into()));
        }
        for v in &mut normal {
            *v /= norm;
        }

        let frx = normal[1].clamp(-1.0, 1.0).asin();
        let fry = (-normal[0]).atan2(normal[2]);
        let (sin_x, cos_x) = frx.sin_cos();
        let (sin_y, cos_y) = fry.sin_cos();
        let across = [cos_y, 0.0, sin_y];
        let down = [sin_x * sin_y, cos_x, -sin_x * cos_y];

        let flat = [
            [
                across[0] * axes[0][0] + across[1] * axes[1][0] + across[2] * axes[2][0],
                across[0] * axes[0][1] + across[1] * axes[1][1] + across[2] * axes[2][1],
            ],
            [
                down[0] * axes[0][0] + down[1] * axes[1][0] + down[2] * axes[2][0],
                down[0] * axes[0][1] + down[1] * axes[1][1] + down[2] * axes[2][1],
            ],
        ];
        Ok(PlacementFrame {
            org,
            frx: frx.to_degrees(),
            fry: fry.to_degrees(),
            flat,
        })
    }
}

/// Maximum timeline frames accepted in a card's text metadata (protects against OOM DoS).
pub const MAX_TEXT_TIMELINE_FRAMES: i64 = 100_000;

/// Evaluates a name card's text timeline and generates ASS v4+ events.
pub struct CardText {
    data: CardTextData,
    effects: HashMap<String, TextEffects>,
    placement: Placement,
    first: i64,
    times: Vec<f64>,
}

impl CardText {
    pub fn new(data: CardTextData, effects: HashMap<String, TextEffects>) -> Result<Self> {
        if !data.show.is_finite()
            || !data.hide.is_finite()
            || !data.lead.is_finite()
            || !data.fit_at.is_finite()
            || !data.text_blur.is_finite()
        {
            return Err(CardError::Parse(
                "non-finite timing/blur values in card text metadata".into(),
            ));
        }
        let placement = Placement::new(data.placement);
        let show = data.show / 1000.0;
        let hide = data.hide / 1000.0;
        let lead = data.lead;
        let first_f = ((show - lead) * FPS - 1e-6).ceil();
        let last_f = ((hide - lead) * FPS - 1e-6).ceil() - 1.0;
        if !first_f.is_finite()
            || !last_f.is_finite()
            || first_f.abs() > 1e12
            || last_f.abs() > 1e12
        {
            return Err(CardError::Parse(
                "card text timeline frame bounds out of range".into(),
            ));
        }
        let first = first_f as i64;
        let last = last_f as i64;
        let times = if last >= first {
            let count = last
                .checked_sub(first)
                .and_then(|d| d.checked_add(1))
                .ok_or_else(|| CardError::Parse("card text timeline frame count overflow".into()))?;
            if count > MAX_TEXT_TIMELINE_FRAMES {
                return Err(CardError::Parse(format!(
                    "card text timeline length {count} exceeds maximum {MAX_TEXT_TIMELINE_FRAMES}"
                )));
            }
            (first..=last)
                .map(|frame| frame as f64 / FPS - show + lead)
                .collect()
        } else {
            Vec::new()
        };
        Ok(Self {
            data,
            effects,
            placement,
            first,
            times,
        })
    }

    pub fn has_language(&self, language: &str) -> bool {
        self.data.languages.contains_key(language)
    }

    pub fn languages(&self) -> impl Iterator<Item = &str> {
        self.data.languages.keys().map(String::as_str)
    }

    fn spans(&self, line: &TextLine) -> Result<Vec<TextSpan>> {
        let curves = &self.data.curves;
        let fade = curves.alpha.get(&line.element).ok_or_else(|| {
            CardError::Parse(format!("missing alpha curve '{}'", line.element))
        })?;
        let slide = curves
            .x
            .get(&line.mover)
            .ok_or_else(|| CardError::Parse(format!("missing x curve '{}'", line.mover)))?;
        let eff = self.effects.get(&line.effects).ok_or_else(|| {
            CardError::Parse(format!("missing text effects '{}'", line.effects))
        })?;
        let at_rest = [Keyframe(0.0, eff.outline.alpha, Some(0.0), Some(0.0))];
        let outline_fade: &[Keyframe] = curves
            .outline
            .get(&line.element)
            .map(Vec::as_slice)
            .unwrap_or(&at_rest);

        let rest = evaluate_curve(slide, self.data.fit_at)?;
        let mut states = Vec::with_capacity(self.times.len());
        for &t in &self.times {
            let alpha = round_decimals(
                evaluate_curve(fade, t)? * evaluate_curve(&curves.content, t)?,
                3,
            );
            let offset = round_decimals(evaluate_curve(slide, t)? - rest, 2);
            let outline_alpha = evaluate_curve(outline_fade, t)?;
            states.push((alpha, offset, outline_alpha));
        }

        let mut out = Vec::new();
        let mut start = self.first;
        let mut i = 0usize;
        while i < states.len() {
            let state = states[i];
            let mut j = i + 1;
            while j < states.len() && states[j] == state {
                j += 1;
            }
            let end = start + (j - i) as i64;
            out.push(TextSpan {
                start,
                end,
                alpha: state.0,
                offset: state.1,
                outline_alpha: state.2,
            });
            start = end;
            i = j;
        }
        Ok(out)
    }

    fn body(
        &self,
        line: &TextLine,
        rest: (f64, f64, f64, f64),
        x: f64,
        y: f64,
        color: &str,
        alpha: f64,
    ) -> Result<String> {
        let (_, rest_across, rest_down, rest_lean) = rest;
        let PlacementFrame {
            org: (sx, sy),
            frx,
            fry,
            flat,
        } = self.placement.frame(x, y)?;
        let (turned, across, down, lean) = text_shape(line, flat);
        let [raw_ink_x, raw_ink_y] = line.ink;
        let ink_x =
            across / rest_across * (raw_ink_x + (lean - rest_lean) * line.ink_per_shear);
        let ink_y = down / rest_down * raw_ink_y;

        let mut tilt = tilt_tags(frx, fry);
        if !tilt.is_empty() || turned.abs() > 5e-4 {
            tilt = format!("\\org({sx:.3},{sy:.3})\\frz{turned:.3}{tilt}");
        }
        let tags = format!(
            "\\an5\\pos({:.3},{:.3}){tilt}{}\\1c{color}\\1a{}",
            sx - ink_x,
            sy - ink_y,
            text_tags(line, across * line.widen, down, lean, self.data.text_blur),
            ass_alpha(alpha)
        );
        let text = match &line.spacing {
            Some(gaps) => spaced(&line.text, gaps, down / line.widen)?,
            None => line.text.clone(),
        };
        Ok(format!("{{{tags}}}{text}"))
    }

    fn line_events(&self, index: usize, line: &TextLine) -> Result<Vec<String>> {
        let eff = self.effects.get(&line.effects).ok_or_else(|| {
            CardError::Parse(format!("missing text effects '{}'", line.effects))
        })?;
        let copies = text_copies(eff);
        let [rest_x, rest_y] = line.rest;
        let rest_flat = self.placement.frame(rest_x, rest_y)?.flat;
        let rest = text_shape(line, rest_flat);
        let mut out = Vec::new();
        for span in self.spans(line)? {
            if span.alpha <= 0.0 {
                continue;
            }
            for copy in &copies {
                let strength = if copy.outlined {
                    copy.alpha * span.outline_alpha
                } else {
                    copy.alpha
                };
                if strength <= 0.0 {
                    continue;
                }
                let x = rest_x + span.offset + copy.x * line.scale;
                let y = rest_y + copy.y * line.scale;
                let body = self.body(line, rest, x, y, copy.color, strength * span.alpha)?;
                out.push(event(10 + 3 * index + copy.layer, span.start, span.end, &body));
            }
        }
        Ok(out)
    }

    /// Generates the ASS `Dialogue:` lines for `language`.
    pub fn events(&self, language: &str) -> Result<Vec<String>> {
        let lines = self.data.languages.get(language).ok_or_else(|| {
            CardError::InvalidArgument(format!("unsupported card language '{language}'"))
        })?;
        let mut out = Vec::new();
        for (index, line) in lines.iter().enumerate() {
            out.extend(self.line_events(index, line)?);
        }
        Ok(out)
    }

    /// Generates the complete ASS v4+ script (header + all `Dialogue:` lines with trailing newlines).
    pub fn script(&self, language: &str) -> Result<String> {
        let header = BURN_HEADER.replace("{font}", game_font_family(language));
        let events = self.events(language)?;
        let extra: usize = events.iter().map(|s| s.len() + 1).sum();
        let mut out = String::with_capacity(header.len() + extra);
        out.push_str(&header);
        for line in events {
            out.push_str(&line);
            out.push('\n');
        }
        Ok(out)
    }
}
