// Charlotte for macOS — Animated Name Card Renderer
// Copyright (C) 2026 Charlotte for macOS contributors
// Derived from The-Steambird/charlotte (GPL-3.0-only)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, version 3 of the License.

//! Pure-Rust animated name-card renderer and C-ABI static library for Charlotte for macOS.
//!
//! Consolidates the display-list loader, `.npy`/`.npz` texture reader, `INTER_AREA`
//! downsampler, screen-space geometry, 12 Unity/miHoYo shaders, starfield renderer,
//! and Unity Hermite text ASS event builder with zero Python/PyO3/NumPy dependencies.

pub mod card;
pub mod ffi;
pub mod geometry;
pub mod material;
pub mod npy;
pub mod picture;
pub mod shaders;
pub mod starfield;
pub mod text;
pub mod texture;
pub mod textures;

use std::fmt;

/// Error returned by name-card loading, parsing, text generation, or rendering operations.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CardError {
    InvalidArgument(String),
    NotFound(String),
    Io(String),
    Parse(String),
    FrameOutOfRange(String),
    BufferTooSmall(String),
    Render(String),
}

impl fmt::Display for CardError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidArgument(m) => write!(f, "invalid argument: {m}"),
            Self::NotFound(m) => write!(f, "not found: {m}"),
            Self::Io(m) => write!(f, "I/O error: {m}"),
            Self::Parse(m) => write!(f, "parse error: {m}"),
            Self::FrameOutOfRange(m) => write!(f, "frame out of range: {m}"),
            Self::BufferTooSmall(m) => write!(f, "buffer too small: {m}"),
            Self::Render(m) => write!(f, "render error: {m}"),
        }
    }
}

impl std::error::Error for CardError {}

pub type Result<T> = std::result::Result<T, CardError>;

#[cfg(test)]
mod tests {
    use std::collections::HashMap;
    use std::ffi::{CStr, CString};
    use std::fs;
    use std::io::Write;
    use std::path::PathBuf;
    use std::ptr;
    use std::sync::Arc;

    use zip::write::SimpleFileOptions;
    use zip::ZipWriter;

    use crate::card::{Card, shared_card_stem};
    use crate::ffi::{
        CharlotteCardInfo, CharlotteCardStatus, charlotte_card_close,
        charlotte_card_composite_frame_rgb, charlotte_card_free_string,
        charlotte_card_generate_text_ass, charlotte_card_open, charlotte_card_render_frame,
        charlotte_card_status_message,
    };
    use crate::geometry::{MeshData, Shape, fill_rings, part_of_quad};
    use crate::material::{Material, MaterialValue};
    use crate::npy::{NpyData, parse_npy, read_npz_rgba_mip};
    use crate::picture::{Mask, Paint, PictureRgb, draw_onto};
    use crate::shaders::{self, Pixel};
    use crate::starfield::Starfield;
    use crate::text::{CardText, Keyframe, boundary_ms, evaluate_curve, timestamp};
    use crate::texture::{Image, Wrap};
    use crate::textures::{area_weights, shrink};

    fn approx_eq(a: f32, b: f32, tol: f32) -> bool {
        (a - b).abs() <= tol
    }

    fn approx_eq_f64(a: f64, b: f64, tol: f64) -> bool {
        (a - b).abs() <= tol
    }

    /// Helper to build a synthetic `.npy` buffer (v1, v2, or v3).
    fn make_npy(version: u8, descr: &str, fortran_order: bool, shape: &[usize], payload: &[u8]) -> Vec<u8> {
        let shape_str = match shape.len() {
            0 => "()".to_owned(),
            1 => format!("({},)", shape[0]),
            _ => format!(
                "({})",
                shape
                    .iter()
                    .map(|d| d.to_string())
                    .collect::<Vec<_>>()
                    .join(", ")
            ),
        };
        let order = if fortran_order { "True" } else { "False" };
        let mut dict = format!("{{'descr': '{descr}', 'fortran_order': {order}, 'shape': {shape_str}, }}");
        let prefix_len = if version == 1 { 10 } else { 12 };
        let pad = (64 - ((prefix_len + dict.len() + 1) % 64)) % 64;
        for _ in 0..pad {
            dict.push(' ');
        }
        dict.push('\n');

        let mut out = Vec::new();
        out.extend_from_slice(b"\x93NUMPY");
        out.push(version);
        out.push(0);
        if version == 1 {
            out.extend_from_slice(&(dict.len() as u16).to_le_bytes());
        } else {
            out.extend_from_slice(&(dict.len() as u32).to_le_bytes());
        }
        out.extend_from_slice(dict.as_bytes());
        out.extend_from_slice(payload);
        out
    }

    fn write_npz(path: &std::path::Path, entries: &[(&str, Vec<u8>)]) {
        let file = fs::File::create(path).unwrap();
        let mut zip = ZipWriter::new(file);
        let opts = SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
        for (name, bytes) in entries {
            zip.start_file(*name, opts).unwrap();
            zip.write_all(bytes).unwrap();
        }
        zip.finish().unwrap();
    }

    fn temp_test_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "charlotte_cards_test_{tag}_{}_{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    // --- 1. Texture wrap & bilinear sampling tests (ported from test_card.py) ---

    #[test]
    fn texture_reads_between_pixel_centers_and_past_edges() {
        let cases = [
            (1.0f32, Wrap::Repeat, 20.0f32),
            (1.25, Wrap::Repeat, 22.5),
            (-0.5, Wrap::Repeat, 20.0),
            (2.5, Wrap::Repeat, 20.0),
            (-0.5, Wrap::Clamp, 10.0),
            (4.0, Wrap::Clamp, 30.0),
            (0.75, Wrap::Mirror, 17.5),
            (3.25, Wrap::Mirror, 27.5),
            (-1.75, Wrap::Mirror, 17.5),
        ];
        for (x, mode, expected) in cases {
            let pixels = vec![[0, 0, 0, 10], [0, 0, 0, 20], [0, 0, 0, 30]];
            let image = Image::new(pixels, 3, 1, [mode, Wrap::Clamp], true).unwrap();
            let read = image.sample_rgba((x + 0.5) / 3.0, 0.5);
            assert!(
                approx_eq(read[3] * 255.0, expected, 1e-3),
                "x={x}, mode={mode:?}: got {}, expected {expected}",
                read[3] * 255.0
            );
        }
    }

    #[test]
    fn npy_v1_v2_v3_and_fortran_order_preserve_channels() {
        // Mirrors test_a_texture_stored_column_by_column_keeps_its_channels:
        // shape (2, 1, 4) in Fortran order -> pixels [[10,20,30,40]], [[50,60,70,80]].
        let fortran_bytes = vec![10u8, 50, 20, 60, 30, 70, 40, 80];
        for version in [1u8, 2, 3] {
            let raw = make_npy(version, "|u1", true, &[2, 1, 4], &fortran_bytes);
            let parsed = parse_npy(&raw).unwrap();
            assert_eq!(parsed.shape, vec![2, 1, 4]);
            assert_eq!(
                parsed.data,
                NpyData::U8(vec![10, 20, 30, 40, 50, 60, 70, 80])
            );
            let NpyData::U8(bytes) = parsed.data else { unreachable!() };
            let px: Vec<[u8; 4]> = bytes.as_chunks::<4>().0.to_vec();
            let img = Image::new(px, 1, 2, [Wrap::Clamp, Wrap::Clamp], true).unwrap();
            let top = img.sample_rgba(0.5, 0.75);
            let bot = img.sample_rgba(0.5, 0.25);
            for (c, expected) in [10.0, 20.0, 30.0, 40.0].into_iter().enumerate() {
                assert!(approx_eq(top[c] * 255.0, expected, 1e-3));
            }
            for (c, expected) in [50.0, 60.0, 70.0, 80.0].into_iter().enumerate() {
                assert!(approx_eq(bot[c] * 255.0, expected, 1e-3));
            }
        }

        // Also test f32 little-endian & big-endian in v2/v3.
        let mut f32_le = Vec::new();
        for v in [1.5f32, -2.25, 3.75, 4.0] {
            f32_le.extend_from_slice(&v.to_le_bytes());
        }
        let parsed_f32 = parse_npy(&make_npy(2, "<f4", false, &[2, 2], &f32_le)).unwrap();
        assert_eq!(parsed_f32.data, NpyData::F32(vec![1.5, -2.25, 3.75, 4.0]));

        // Reject truncated payload and bad magic.
        assert!(parse_npy(b"not_npy").is_err());
        let mut truncated = make_npy(1, "|u1", false, &[2, 2, 4], &[0u8; 16]);
        truncated.pop();
        assert!(parse_npy(&truncated).is_err());
    }

    #[test]
    fn npz_mip_level_selection_and_clamping() {
        let dir = temp_test_dir("npz");
        let npz_path = dir.join("tex.npz");
        let level0 = make_npy(1, "|u1", false, &[2, 2, 4], &[10u8; 16]);
        let level1 = make_npy(1, "|u1", false, &[1, 1, 4], &[200u8; 4]);
        write_npz(&npz_path, &[("pixels.npy", level0), ("level1.npy", level1)]);

        let (h0, w0, p0) = read_npz_rgba_mip(&npz_path, 0).unwrap();
        assert_eq!((h0, w0), (2, 2));
        assert_eq!(p0[0], [10, 10, 10, 10]);

        let (h1, w1, p1) = read_npz_rgba_mip(&npz_path, 1).unwrap();
        assert_eq!((h1, w1), (1, 1));
        assert_eq!(p1[0], [200, 200, 200, 200]);

        // Mip level past last clamps to last stored level.
        let (h9, w9, p9) = read_npz_rgba_mip(&npz_path, 9).unwrap();
        assert_eq!((h9, w9), (1, 1));
        assert_eq!(p9[0], [200, 200, 200, 200]);

        let _ = fs::remove_dir_all(&dir);
    }

    // --- 2. Geometry & INTER_AREA tests (ported from test_card.py) ---

    #[test]
    fn fill_rings_covers_area_with_hole() {
        let outer = vec![0.25, 0.25, 4.25, 0.25, 4.25, 4.25, 0.25, 4.25];
        let hole = vec![2.0, 2.0, 3.0, 2.0, 3.0, 3.0, 2.0, 3.0];
        let cover = fill_rings(&[outer, hole], 6, 6, 1.0);
        let row2 = &cover[2 * 6..3 * 6];
        for (got, exp) in row2.iter().zip([0.75, 1.0, 0.0, 1.0, 0.25, 0.0]) {
            assert!(approx_eq(*got, exp, 1e-6), "got {got}, expected {exp}");
        }
        assert!(approx_eq(cover[0], 0.75 * 0.75, 1e-6));
        assert_eq!(cover[5 * 6..6 * 6].iter().sum::<f32>(), 0.0);
    }

    #[test]
    fn perspective_quad_reads_center_at_diagonal_intersection() {
        let corners = [[0.5, 0.5], [16.5, 0.5], [4.5, 12.5], [12.5, 12.5]];
        let layers = Shape::quad(&corners, 1.0).unwrap().layers(20, 20);
        assert_eq!(layers.len(), 1);
        let layer = &layers[0];
        let idx = (8 - layer.area.top) * layer.area.width() + (8 - layer.area.left);
        assert!(layer.covered[idx]);
        assert!(approx_eq(layer.reads[idx][0], 0.5, 1e-6));
        assert!(approx_eq(layer.reads[idx][1], 0.5, 1e-6));
    }

    #[test]
    fn part_of_quad_preserves_rotated_sprite_position() {
        let q = [[0.0, 10.0], [0.0, 0.0], [10.0, 10.0]];
        let part = part_of_quad(&q, [0.25, 0.5, 0.5, 0.25]).unwrap();
        assert_eq!(part, vec![[5.0, 7.5], [5.0, 2.5], [7.5, 7.5]]);
    }

    #[test]
    fn mesh_interpolates_vertex_alpha_by_points_not_coords() {
        let mesh = MeshData::new(
            vec![[0.0, 0.0], [16.0, 0.0], [0.0, 16.0]],
            vec![[0, 1, 2]],
            &[[0.0, 1.0], [0.0, 0.0], [1.0, 0.0]],
            &[[1, 2, 0]],
            Some(&[0.0, 1.0, 0.0]),
        )
        .unwrap();
        let shape = mesh.shape([[1.0, 0.0, 0.0], [0.0, 1.0, 0.0]], 1.0, None).unwrap();
        let layers = shape.layers(20, 20);
        assert_eq!(layers.len(), 1);
        let layer = &layers[0];
        let idx_a = (0 - layer.area.top) * layer.area.width() + (14 - layer.area.left);
        let idx_b = (14 - layer.area.top) * layer.area.width() + (0 - layer.area.left);
        assert!(layer.covered[idx_a]);
        assert!(layer.covered[idx_b]);
        assert!(approx_eq(layer.reads[idx_a][2], 14.5 / 16.0, 1e-6));
        assert!(approx_eq(layer.reads[idx_b][2], 0.5 / 16.0, 1e-6));
    }

    #[test]
    fn mesh_self_overlap_produces_ordered_layers_with_top_left_rule() {
        let mesh = MeshData::new(
            vec![
                [0.0, 0.0],
                [8.0, 0.0],
                [8.0, 8.0],
                [0.0, 8.0],
                [4.0, 0.0],
                [0.0, 4.0],
            ],
            vec![[0, 1, 2], [0, 2, 3], [0, 4, 5]],
            &[[0.0, 0.0]; 6],
            &[[0, 1, 2], [0, 2, 3], [0, 4, 5]],
            None,
        )
        .unwrap();
        let layers = mesh
            .shape([[1.0, 0.0, 0.0], [0.0, 1.0, 0.0]], 1.0, None)
            .unwrap()
            .layers(8, 8);
        assert_eq!(layers.len(), 2);
        assert!(layers[0].covered.iter().all(|&c| c));
        for y in 0..8 {
            for x in 0..8 {
                assert_eq!(layers[1].covered[y * 8 + x], x + y < 3);
            }
        }
    }

    #[test]
    fn shrink_matches_opencv_inter_area() {
        let image = [[0.0f32], [4.0], [8.0], [12.0]];
        let rows = area_weights(1, 1, 0, 1);
        let cols = area_weights(4, 3, 0, 3);
        let out = shrink(&image, 4, &rows, &cols);
        assert_eq!(out.len(), 3);
        for (got, exp) in out.iter().zip([1.0f32, 6.0, 11.0]) {
            assert!(approx_eq(got[0], exp, 1e-6), "got {}, exp {exp}", got[0]);
        }
    }

    // --- 3. Unity Hermite curve & ASS timing tests ---

    #[test]
    fn hermite_curve_and_step_slopes() {
        // Linear curve: v0=0, v1=1, m0=1, m1=1 over [0, 1] -> exact identity.
        let linear = vec![
            Keyframe(0.0, 0.0, Some(1.0), Some(1.0)),
            Keyframe(1.0, 1.0, Some(1.0), Some(1.0)),
        ];
        assert!(approx_eq_f64(evaluate_curve(&linear, -0.5).unwrap(), 0.0, 1e-12));
        assert!(approx_eq_f64(evaluate_curve(&linear, 0.25).unwrap(), 0.25, 1e-12));
        assert!(approx_eq_f64(evaluate_curve(&linear, 0.75).unwrap(), 0.75, 1e-12));
        assert!(approx_eq_f64(evaluate_curve(&linear, 2.0).unwrap(), 1.0, 1e-12));

        // Smoothstep: v0=0, v1=1, m0=0, m1=0 -> 3s^2 - 2s^3.
        let smooth = vec![
            Keyframe(0.0, 0.0, Some(0.0), Some(0.0)),
            Keyframe(2.0, 1.0, Some(0.0), Some(0.0)),
        ];
        assert!(approx_eq_f64(evaluate_curve(&smooth, 1.0).unwrap(), 0.5, 1e-12));
        assert!(approx_eq_f64(
            evaluate_curve(&smooth, 0.5).unwrap(),
            3.0 * 0.0625 - 2.0 * 0.015625,
            1e-12
        ));

        // Infinite (null) slope holds left value.
        let stepped = vec![
            Keyframe(0.0, 0.2, Some(0.0), None),
            Keyframe(1.0, 0.9, Some(0.0), Some(0.0)),
        ];
        assert!(approx_eq_f64(evaluate_curve(&stepped, 0.5).unwrap(), 0.2, 1e-12));
        assert!(approx_eq_f64(evaluate_curve(&stepped, 1.0).unwrap(), 0.9, 1e-12));

        // ASS boundary timing.
        assert_eq!(boundary_ms(180), 5980);
        assert_eq!(timestamp(180), "0:00:05.98");
        assert_eq!(shared_card_stem("Cs_Test_Boy"), "Cs_Test");
        assert_eq!(shared_card_stem("Cs_Test_Girl"), "Cs_Test");
        assert_eq!(shared_card_stem("Cs_Test"), "Cs_Test");
    }

    // --- 4. All 12 shader ports + Starfield + SmoothMask unit coverage ---

    fn white_linear_image() -> Arc<Image> {
        Arc::new(Image::new(vec![[255, 255, 255, 255]; 4], 2, 2, [Wrap::Repeat, Wrap::Repeat], true).unwrap())
    }

    fn gray_linear_image(r: u8, g: u8, b: u8, a: u8) -> Arc<Image> {
        Arc::new(Image::new(vec![[r, g, b, a]; 4], 2, 2, [Wrap::Repeat, Wrap::Repeat], true).unwrap())
    }

    fn add_tex_uniforms(map: &mut HashMap<String, MaterialValue>, prefix: &str) {
        map.insert(format!("{prefix}_ST"), MaterialValue::Array(vec![1.0, 1.0, 0.0, 0.0]));
        map.insert(format!("{prefix}_TexelSize"), MaterialValue::Array(vec![0.5, 0.5]));
        map.insert(format!("{prefix}_MirrorAdapt"), MaterialValue::Array(vec![1.0, 1.0]));
        map.insert(format!("{prefix}_FlipU"), MaterialValue::Scalar(0.0));
        map.insert(format!("{prefix}_FlipV"), MaterialValue::Scalar(0.0));
        map.insert(format!("{prefix}_SwapUV"), MaterialValue::Scalar(0.0));
        map.insert(format!("{prefix}_ClampU"), MaterialValue::Scalar(0.0));
        map.insert(format!("{prefix}_ClampV"), MaterialValue::Scalar(0.0));
        map.insert(format!("{prefix}_Uspeed"), MaterialValue::Scalar(0.0));
        map.insert(format!("{prefix}_Vspeed"), MaterialValue::Scalar(0.0));
    }

    #[test]
    fn all_twelve_shaders_and_starfield_and_smooth_mask_execute_cleanly() {
        let img = gray_linear_image(128, 255, 64, 200);
        let white = white_linear_image();
        let px = Pixel {
            u: 0.5,
            v: 0.5,
            alpha: 0.8,
            screen: [0.5, 0.5],
        };

        let mut base_vals: HashMap<String, MaterialValue> = HashMap::new();
        for prefix in [
            "_BaseTex",
            "_NoiseTex",
            "_NoiseTex01",
            "_NoiseTexA",
            "_NoiseTexB",
            "_BaseTexA",
            "_BaseTexB",
            "_DissolveTex",
            "_MaskTex",
            "_MaskTex2",
            "_MaskTexture",
            "_MaskTexture02",
            "_MaskTex02",
            "_NoiseMaskTex",
        ] {
            add_tex_uniforms(&mut base_vals, prefix);
        }
        let scalars: &[(&str, f64)] = &[
            ("_SrcBlendMode", 5.0),
            ("_DstBlendMode", 10.0),
            ("_ColorBrightness", 1.0),
            ("_AlphaBrightness", 1.0),
            ("_ColorScaler", 1.0),
            ("_Alpha", 0.5),
            ("_Alpha_BG", 0.0),
            ("_VertexColorRGBToggle", 1.0),
            ("_VertexColorAToggle", 1.0),
            ("_NoiseMaskTexToggle", 1.0),
            ("_NoiseTexChannelSwitch", 0.0),
            ("_NoiseTex01ChannelToggle", 0.0),
            ("_Noise_Brightness", 0.1),
            ("_Noise_Offset", 0.0),
            ("_NoiseIntensityOnBaseTex", 0.5),
            ("_NoiseIntensityOnDissolve", 0.5),
            ("_NoiseIntensityOnMask", 0.5),
            ("_NoiseIntensityOnMask02", 0.5),
            ("_BaseTexColorChannelSwitch", 0.0),
            ("_BaseTexAlphaChannelSwitch", 0.0),
            ("_BaseTexColorChannelToggle", 0.0),
            ("_BaseTexAlphaChannelToggle", 0.0),
            ("_BaseTexGradientOffset", 0.0),
            ("_BaseTexGradientSoftness", 1.0),
            ("_BaseTexAlphaBrightness", 1.0),
            ("_BaseTexAlphaScaler", 1.0),
            ("_DirectionDissolveToggle", 1.0),
            ("_VertColADirectionDissolve", 0.0),
            ("_DirectionDissolveValue", 0.2),
            ("_DirectionDissolveTexWeight", 0.5),
            ("_DissolveEdgeFade", 0.2),
            ("_DissolveEdgeColorWidth", 0.1),
            ("_DissolveEdgeColorFade", 0.1),
            ("_DissolveTexChannelSwitch", 0.0),
            ("_DissolveTexInvertToggle", 0.0),
            ("_DissolveTexUVRandomToggle", 0.0),
            ("_NoiseTexUVRandomToggle", 0.0),
            ("_NoiseTex01UVmoveRandomToggle", 0.0),
            ("_UmoveRandomToggle", 0.0),
            ("_VmoveRandomToggle", 0.0),
            ("_BaseTexURandomToggle", 0.0),
            ("_BaseTexVRandomToggle", 0.0),
            ("_MaskTexChannelSwitch", 3.0),
            ("_MaskTexInvertToggle", 0.0),
            ("_MaskTexGradientOffset", 0.0),
            ("_MaskTexGradientSoftness", 1.0),
            ("_NoiseMaskTexChannelSwitch", 3.0),
            ("_NoiseMaskTexInvertToggle", 0.0),
            ("_NoiseMaskTexGradientOffset", 0.0),
            ("_NoiseMaskTexGradientSoftness", 1.0),
            ("_MaskTexChannelToggle", 3.0),
            ("_MaskTex02ChannelToggle", 3.0),
            ("_MaskTexScaler", 1.0),
            ("_MaskTex02Scaler", 1.0),
            ("_MaskTexBrightness", 1.0),
            ("_MaskTex2ChannelSwitch", 3.0),
            ("_MaskTex2Brightness", 1.0),
            ("_MaskTexBlendModeToggle", 0.0),
            ("_MaskTex2BlendModeToggle", 0.0),
            ("_2MaskTexBlendModeToggle", 0.0),
            ("_UseCustom2ColorToggle", 1.0),
            ("_LerpAlphaScaler", 1.0),
            ("_AlphaEdgeFade", 2.0),
            ("_NoiseUVSpace", 0.0),
            ("_SwitchNoiseTexChannel", 0.0),
            ("_SwitchBaseTexChannel", 0.0),
            ("_NoiseA_Brightness", 0.2),
            ("_NoiseB_Brightness", 0.2),
            ("_BaseAOffset", 0.0),
            ("_BaseBOffset", 0.0),
            ("_BaseAContrast", 1.0),
            ("_BaseBContrast", 1.0),
            ("_BaseAStrength", 1.0),
            ("_BaseBStrength", 1.0),
        ];
        for &(k, v) in scalars {
            base_vals.insert(k.to_owned(), MaterialValue::Scalar(v));
        }
        let arrays: &[(&str, &[f64])] = &[
            ("_MainColor", &[1.0, 1.0, 1.0, 1.0]),
            ("_DayColor", &[1.0, 1.0, 1.0, 1.0]),
            ("_BaseColor", &[1.0, 1.0, 1.0, 1.0]),
            ("_BaseTexLerpColorDark", &[0.1, 0.2, 0.3, 1.0]),
            ("_BaseTexLerpColorLight", &[0.9, 0.8, 0.7, 1.0]),
            ("_DirectionDissolveDir", &[1.0, 0.0, 0.0]),
            ("_DissolveEdgeColor", &[1.0, 0.5, 0.0, 1.0]),
            ("_LerpColorDark", &[0.1, 0.1, 0.1, 1.0]),
            ("_LerpColorLight", &[1.0, 1.0, 1.0, 1.0]),
            ("_ColorDarkA", &[0.1, 0.2, 0.3, 1.0]),
            ("_ColorLightA", &[0.4, 0.5, 0.6, 1.0]),
            ("_ColorDarkB", &[0.2, 0.3, 0.4, 1.0]),
            ("_ColorLightB", &[0.7, 0.8, 0.9, 1.0]),
        ];
        for &(k, v) in arrays {
            base_vals.insert(k.to_owned(), MaterialValue::Array(v.to_vec()));
        }

        let keywords = vec![
            "ENABLE_NOISE_TEX_ON".to_owned(),
            "ENABLE_BASE_TEX_ON".to_owned(),
            "ENABLE_DISSOLVE_ON".to_owned(),
            "ENABLE_MASK_TEX_ON".to_owned(),
            "_NOISETEXTOGGLE_ON".to_owned(),
            "_NOISETEXTOGGLEONBASETEX_ON".to_owned(),
            "_MASKTEXTOGGLE_ON".to_owned(),
        ];
        let textures: Vec<(&str, Arc<Image>)> = vec![
            ("_MainTex", Arc::clone(&img)),
            ("_BaseTex", Arc::clone(&img)),
            ("_NoiseTex", Arc::clone(&img)),
            ("_NoiseTex01", Arc::clone(&img)),
            ("_NoiseMaskTex", Arc::clone(&white)),
            ("_DissolveTex", Arc::clone(&white)),
            ("_MaskTex", Arc::clone(&white)),
            ("_MaskTex2", Arc::clone(&white)),
            ("_MaskTexture", Arc::clone(&white)),
            ("_MaskTexture02", Arc::clone(&white)),
        ];
        let mut streams = HashMap::new();
        streams.insert("texcoord0_zw".to_owned(), vec![0.1, 0.2]);
        streams.insert("texcoord1".to_owned(), vec![0.2, 0.3, 0.4, 1.0]);
        streams.insert("texcoord2".to_owned(), vec![0.8, 0.7, 0.6, 1.0]);
        streams.insert("texcoord3".to_owned(), vec![0.1, 0.2, 0.3, 1.0]);

        let mat = Material {
            keywords: &keywords,
            textures: &textures,
            base_values: &base_vals,
            override_values: None,
            streams: Some(&streams),
            time: 1.5,
            color: [1.0, 0.9, 0.8],
        };

        let all_ports = [
            "dissolve_particle",
            "dissolve_4texs",
            "dissolve_4texs_remap",
            "uv_move_2mask_particle",
            "uv_move_new_particle",
            "uv_move_two_color_particle",
            "one_channel_particle",
            "scene_one_channel_particle",
            "ui_base",
            "ui_default",
            "ui_uv_move",
            "random_distortion",
        ];
        for name in all_ports {
            let port = shaders::build_port(name, &mat)
                .unwrap_or_else(|e| panic!("shader '{name}' failed to build: {e}"));
            let out = port.pixel(&px);
            assert!(
                out.iter().all(|v| v.is_finite() && *v >= 0.0 && *v <= 1.0),
                "shader '{name}' produced invalid pixel {out:?}"
            );
        }
        assert!(shaders::build_port("nonexistent", &mat).is_err());

        // Starfield check.
        let mut sf_vals = HashMap::new();
        for &(k, v) in &[
            ("_UseScreenAspect", 1.0),
            ("_ScreenTex_UTiling", 1.0),
            ("_ScreenTex_VTiling", 1.0),
            ("_ScreenTex_USpeed", 0.01),
            ("_ScreenTex_VSpeed", 0.0),
            ("_CubeScreenLerp", 0.8),
            ("_ColorBrightness", 1.2),
            ("_ShinePower", 2.0),
            ("_ShineBrightness", 1.5),
            ("_Fresnal_Scale", 1.0),
            ("_Fresnal_Power", 2.0),
            ("_FresnalColorBrightness", 1.0),
        ] {
            sf_vals.insert(k.to_owned(), MaterialValue::Scalar(v));
        }
        sf_vals.insert("_Fresnal_Color".to_owned(), MaterialValue::Array(vec![0.2, 0.4, 0.8, 1.0]));
        sf_vals.insert("_FakeDarkColor".to_owned(), MaterialValue::Array(vec![0.9, 0.9, 0.9, 1.0]));
        let sf_tex = vec![("_ScreenTex", Arc::clone(&img))];
        let sf_mat = Material {
            keywords: &[],
            textures: &sf_tex,
            base_values: &sf_vals,
            override_values: None,
            streams: None,
            time: 10.0,
            color: [1.0, 1.0, 1.0],
        };
        let mut unset = HashMap::new();
        unset.insert("_CubeMap".to_owned(), 0.25f32);
        unset.insert("_ShineTex".to_owned(), 0.5f32);
        let sf = Starfield::new(&sf_mat, &unset, 1200.0).unwrap();
        let light = sf.light(0.5, 0.5);
        assert!(light.iter().all(|v| v.is_finite() && *v >= 0.0 && *v <= 1.0));

        // SmoothMask 9-slice + horizontal fill test.
        let mask_img = Arc::new(
            Image::new(vec![[255, 255, 255, 255]; 4], 2, 2, [Wrap::Clamp, Wrap::Clamp], true).unwrap(),
        );
        let cmap = crate::geometry::corner_map([[0.0, 0.0], [10.0, 0.0], [0.0, 10.0]]).unwrap();
        let mask = Mask::new(
            mask_img,
            cmap,
            0.5,
            Some(([0.2, 0.2, 0.2, 0.2], [0.2, 0.2, 0.2, 0.2])),
        );
        let shape = Shape::quad(&[[0.0, 0.0], [10.0, 0.0], [0.0, 10.0]], 1.0).unwrap();
        let ui_port = shaders::build_port("ui_default", &mat).unwrap();
        let mut fb = vec![[0.0f32; 3]; 100];
        let mut target = PictureRgb {
            pixels: &mut fb,
            height: 10,
            width: 10,
        };
        let paint = Paint {
            port: &*ui_port,
            alpha: 1.0,
            tile: [0.0, 0.0, 1.0, 1.0],
            fine: 1,
            mask: Some(&mask),
        };
        draw_onto(&mut target, &shape, &paint).unwrap();
        // Left half (x < 5) covered, right half (x >= 5) clipped by fill=0.5.
        assert!(fb[5 * 10 + 2][1] > 0.5);
        assert_eq!(fb[5 * 10 + 7], [0.0, 0.0, 0.0]);
    }

    // --- 5. Synthetic end-to-end Card + C-ABI lifecycle & error handling tests ---

    fn write_synthetic_card(dir: &std::path::Path) {
        fs::create_dir_all(dir.join("textures")).unwrap();
        // Solid red 2x2 opaque RGBA texture.
        let red_px = [255u8, 0, 0, 255].repeat(4);
        write_npz(
            &dir.join("textures").join("TestTex.npz"),
            &[("pixels.npy", make_npy(1, "|u1", false, &[2, 2, 4], &red_px))],
        );

        let card_json = serde_json::json!({
            "first": 100,
            "clamped": ["TestTex"],
            "linear": ["TestTex"],
            "sound": {
                "file": "TestSfx.flac",
                "start": 3.5,
                "gain": 0.75
            },
            "materials": {
                "MatRed": {
                    "keywords": [],
                    "textures": { "_MainTex": "TestTex" },
                    "values": {
                        "_SrcBlendMode": 5.0,
                        "_DstBlendMode": 10.0,
                        "_ColorScaler": 1.0
                    }
                }
            },
            "frames": [
                [
                    {
                        "shade": [
                            {
                                "port": "ui_base",
                                "material": "MatRed",
                                "time": 0.0,
                                "color": [1.0, 1.0, 1.0],
                                "alpha": 0.5,
                                "corners": [[0.0, 0.0], [2560.0, 0.0], [0.0, 1440.0]]
                            }
                        ]
                    },
                    { "ass": true }
                ]
            ],
            "effects": {
                "title": {
                    "outline": { "color": "&H001477&", "alpha": 1.0, "distance": [1.0, -1.0] },
                    "shadow": { "color": "&H001477&", "alpha": 0.25, "distance": [-1.0, -3.0] }
                }
            },
            "card": {
                "placement": [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]],
                "show": 3333.333,
                "hide": 3400.0,
                "lead": 0.0,
                "fit_at": 0.0,
                "text_blur": 0.2,
                "curves": {
                    "content": [[0.0, 1.0, 0.0, 0.0]],
                    "alpha": { "el0": [[0.0, 1.0, 0.0, 0.0]] },
                    "x": { "mv0": [[0.0, 0.0, 0.0, 0.0]] }
                },
                "languages": {
                    "EN": [{
                        "effects": "title",
                        "element": "el0",
                        "mover": "mv0",
                        "rest": [100.0, 100.0],
                        "ink": [0.0, 0.0],
                        "ink_per_shear": 0.0,
                        "size": 24.0,
                        "scale": 1.0,
                        "slant": 0.0,
                        "italic": false,
                        "widen": 1.0,
                        "text": "Hi",
                        "spacing": [0.5]
                    }],
                    "JP": [{
                        "effects": "title",
                        "element": "el0",
                        "mover": "mv0",
                        "rest": [100.0, 100.0],
                        "ink": [0.0, 0.0],
                        "ink_per_shear": 0.0,
                        "size": 24.0,
                        "scale": 1.0,
                        "slant": 0.0,
                        "italic": false,
                        "widen": 1.0,
                        "text": "こんにちは",
                        "spacing": [0.0, 0.0, 0.0, 0.0]
                    }]
                }
            }
        });
        fs::write(
            dir.join("Cs_Synth.json"),
            serde_json::to_vec(&card_json).unwrap(),
        )
        .unwrap();
    }

    #[test]
    fn ffi_lifecycle_rendering_ass_and_error_paths() {
        let dir = temp_test_dir("ffi");
        write_synthetic_card(&dir);

        let c_dir = CString::new(dir.to_str().unwrap()).unwrap();
        let c_stem = CString::new("Cs_Synth_Boy").unwrap();
        let c_en = CString::new("EN").unwrap();
        let c_jp = CString::new("JP").unwrap();
        let c_bad_stem = CString::new("../escape").unwrap();
        let c_bad_lang = CString::new("XX").unwrap();

        let mut info = CharlotteCardInfo {
            first_frame: 0,
            last_frame: 0,
            frame_count: 0,
            width: 0,
            height: 0,
            has_sound: false,
            sound_start_seconds: 0.0,
            sound_gain: 0.0,
            sound_file: [0; 256],
        };
        let mut err_buf = [0i8; 256];

        // Error paths: null pointers, traversal stem, invalid dims, missing lang.
        unsafe {
            assert!(
                charlotte_card_open(
                    ptr::null(),
                    c_stem.as_ptr(),
                    c_en.as_ptr(),
                    16,
                    9,
                    &mut info,
                    err_buf.as_mut_ptr(),
                    err_buf.len()
                )
                .is_null()
            );
            assert!(
                !CStr::from_ptr(err_buf.as_ptr()).to_str().unwrap().is_empty()
            );

            assert!(
                charlotte_card_open(
                    c_dir.as_ptr(),
                    c_bad_stem.as_ptr(),
                    c_en.as_ptr(),
                    16,
                    9,
                    &mut info,
                    err_buf.as_mut_ptr(),
                    err_buf.len()
                )
                .is_null()
            );

            assert!(
                charlotte_card_open(
                    c_dir.as_ptr(),
                    c_stem.as_ptr(),
                    c_en.as_ptr(),
                    0,
                    9,
                    &mut info,
                    err_buf.as_mut_ptr(),
                    err_buf.len()
                )
                .is_null()
            );

            assert!(
                charlotte_card_open(
                    c_dir.as_ptr(),
                    c_stem.as_ptr(),
                    c_bad_lang.as_ptr(),
                    16,
                    9,
                    &mut info,
                    err_buf.as_mut_ptr(),
                    err_buf.len()
                )
                .is_null()
            );

            // Safe NULL frees/closes.
            charlotte_card_close(ptr::null_mut());
            charlotte_card_free_string(ptr::null_mut());
            assert_eq!(
                CStr::from_ptr(charlotte_card_status_message(
                    CharlotteCardStatus::Ok as u32
                ))
                .to_str()
                .unwrap(),
                "ok"
            );
            assert_eq!(
                CStr::from_ptr(charlotte_card_status_message(999))
                    .to_str()
                    .unwrap(),
                "unknown status"
            );
            assert_eq!(
                CStr::from_ptr(charlotte_card_status_message(u32::MAX))
                    .to_str()
                    .unwrap(),
                "unknown status"
            );

            // Valid open (EN).
            let ctx = charlotte_card_open(
                c_dir.as_ptr(),
                c_stem.as_ptr(),
                c_en.as_ptr(),
                16,
                9,
                &mut info,
                err_buf.as_mut_ptr(),
                err_buf.len(),
            );
            assert!(!ctx.is_null(), "open failed: {:?}", CStr::from_ptr(err_buf.as_ptr()));
            assert_eq!(info.first_frame, 100);
            assert_eq!(info.last_frame, 100);
            assert_eq!(info.frame_count, 1);
            assert_eq!(info.width, 16);
            assert_eq!(info.height, 9);
            assert!(info.has_sound);
            assert!(approx_eq_f64(info.sound_start_seconds, 3.5, 1e-9));
            assert!(approx_eq_f64(info.sound_gain, 0.75, 1e-9));
            assert_eq!(
                CStr::from_ptr(info.sound_file.as_ptr()).to_str().unwrap(),
                "TestSfx.flac"
            );

            // ASS generation (EN uses SDK_SC_Web).
            let mut ass_ptr = ptr::null_mut();
            let mut ass_len = 0usize;
            assert_eq!(
                charlotte_card_generate_text_ass(ctx, &mut ass_ptr, &mut ass_len),
                CharlotteCardStatus::Ok
            );
            assert!(!ass_ptr.is_null());
            let ass_str = CStr::from_ptr(ass_ptr).to_str().unwrap();
            assert_eq!(ass_str.len(), ass_len);
            assert!(ass_str.contains("Style: Card,SDK_SC_Web,"));
            assert_eq!(ass_str.matches("Dialogue:").count(), 10);
            charlotte_card_free_string(ass_ptr);

            // Render RGBA + error cases.
            let mut small = vec![0.0f32; 4];
            assert_eq!(
                charlotte_card_render_frame(ctx, 0, small.as_mut_ptr(), small.len()),
                CharlotteCardStatus::ErrBufferTooSmall
            );
            let mut rgba = vec![0.0f32; 16 * 9 * 4];
            assert_eq!(
                charlotte_card_render_frame(ctx, 1, rgba.as_mut_ptr(), rgba.len()),
                CharlotteCardStatus::ErrFrameOutOfRange
            );
            assert_eq!(
                charlotte_card_render_frame(ctx, 0, rgba.as_mut_ptr(), rgba.len()),
                CharlotteCardStatus::Ok
            );
            // Premultiplied red with alpha 0.5 -> [0.5, 0.0, 0.0, 0.5].
            assert!(approx_eq(rgba[0], 0.5, 1e-5));
            assert!(approx_eq(rgba[1], 0.0, 1e-5));
            assert!(approx_eq(rgba[2], 0.0, 1e-5));
            assert!(approx_eq(rgba[3], 0.5, 1e-5));

            // Composite RGB with synthetic blue text burn over [0.2, 0.2, 0.2] background.
            let mut rgb = vec![0.2f32; 16 * 9 * 3];
            let burn_black: Vec<f32> = [0.0f32, 0.0, 0.5].repeat(16 * 9);
            let burn_white: Vec<f32> = [0.5f32, 0.5, 1.0].repeat(16 * 9);
            // Reject single-NULL burn pointer.
            assert_eq!(
                charlotte_card_composite_frame_rgb(
                    ctx,
                    0,
                    rgb.as_mut_ptr(),
                    rgb.len(),
                    burn_black.as_ptr(),
                    ptr::null(),
                    burn_black.len()
                ),
                CharlotteCardStatus::ErrInvalidArgument
            );
            assert_eq!(
                charlotte_card_composite_frame_rgb(
                    ctx,
                    0,
                    rgb.as_mut_ptr(),
                    rgb.len(),
                    burn_black.as_ptr(),
                    burn_white.as_ptr(),
                    burn_black.len()
                ),
                CharlotteCardStatus::Ok
            );
            // After shade: [0.2*0.5 + 0.5, 0.2*0.5, 0.2*0.5] = [0.6, 0.1, 0.1].
            // After ass over(px, black=[0,0,0.5], white=[0.5,0.5,1.0]):
            // px * 0.5 + black = [0.3, 0.05, 0.55].
            assert!(approx_eq(rgb[0], 0.3, 1e-5));
            assert!(approx_eq(rgb[1], 0.05, 1e-5));
            assert!(approx_eq(rgb[2], 0.55, 1e-5));

            charlotte_card_close(ctx);

            // JP uses SDK_JP_Web.
            let jp_ctx = charlotte_card_open(
                c_dir.as_ptr(),
                c_stem.as_ptr(),
                c_jp.as_ptr(),
                16,
                9,
                ptr::null_mut(),
                ptr::null_mut(),
                0,
            );
            assert!(!jp_ctx.is_null());
            let mut jp_ass = ptr::null_mut();
            let mut jp_len = 0usize;
            assert_eq!(
                charlotte_card_generate_text_ass(jp_ctx, &mut jp_ass, &mut jp_len),
                CharlotteCardStatus::Ok
            );
            let jp_str = CStr::from_ptr(jp_ass).to_str().unwrap();
            assert!(jp_str.contains("Style: Card,SDK_JP_Web,"));
            charlotte_card_free_string(jp_ass);
            charlotte_card_close(jp_ctx);
        }

        // Verify Card::open direct Rust API.
        let card = Card::open(&dir, "Cs_Synth_Girl").unwrap();
        assert_eq!(card.frame_count(), 1);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn card_text_empty_timeline_produces_no_events() {
        let data = serde_json::from_value(serde_json::json!({
            "placement": [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]],
            "show": 1000.0,
            "hide": 1000.0,
            "lead": 0.0,
            "fit_at": 0.0,
            "text_blur": 0.0,
            "curves": {
                "content": [[0.0, 1.0, 0.0, 0.0]],
                "alpha": { "a": [[0.0, 1.0, 0.0, 0.0]] },
                "x": { "m": [[0.0, 0.0, 0.0, 0.0]] }
            },
            "languages": {
                "EN": [{
                    "effects": "t",
                    "element": "a",
                    "mover": "m",
                    "rest": [0.0, 0.0],
                    "ink": [0.0, 0.0],
                    "ink_per_shear": 0.0,
                    "size": 20.0,
                    "scale": 1.0,
                    "slant": 0.0,
                    "italic": false,
                    "widen": 1.0,
                    "text": "X"
                }]
            }
        }))
        .unwrap();
        let effects = serde_json::from_value(serde_json::json!({
            "t": {
                "outline": { "color": "&H000000&", "alpha": 1.0, "distance": [1.0, 1.0] },
                "shadow": { "color": "&H000000&", "alpha": 0.0, "distance": [0.0, 0.0] }
            }
        }))
        .unwrap();
        let text = CardText::new(data, effects).unwrap();
        assert!(text.events("EN").unwrap().is_empty());
    }

    #[test]
    fn audit_regression_ffi_bounds_aliasing_alignment_dos_and_edge_hardening() {
        let dir = temp_test_dir("audit_regressions");
        write_synthetic_card(&dir);

        let c_dir = CString::new(dir.to_str().unwrap()).unwrap();
        let c_stem = CString::new("Cs_Synth_Boy").unwrap();
        let c_en = CString::new("EN").unwrap();
        let c_dot = CString::new(".").unwrap();
        let c_dot_boy = CString::new("._Boy").unwrap();
        let mut err_buf = [0i8; 256];

        unsafe {
            // 1. Huge dimensions overflowing isize::MAX bytes (1e9 x 1e9 x 4 * 4 > isize::MAX).
            assert!(
                charlotte_card_open(
                    c_dir.as_ptr(),
                    c_stem.as_ptr(),
                    c_en.as_ptr(),
                    1_000_000_000,
                    1_000_000_000,
                    ptr::null_mut(),
                    err_buf.as_mut_ptr(),
                    err_buf.len()
                )
                .is_null()
            );

            // 2. Reject "." and "._Boy" stems.
            assert!(
                charlotte_card_open(
                    c_dir.as_ptr(),
                    c_dot.as_ptr(),
                    c_en.as_ptr(),
                    16,
                    9,
                    ptr::null_mut(),
                    err_buf.as_mut_ptr(),
                    err_buf.len()
                )
                .is_null()
            );
            assert!(
                charlotte_card_open(
                    c_dir.as_ptr(),
                    c_dot_boy.as_ptr(),
                    c_en.as_ptr(),
                    16,
                    9,
                    ptr::null_mut(),
                    err_buf.as_mut_ptr(),
                    err_buf.len()
                )
                .is_null()
            );

            // 3. Reject misaligned out_info pointer in open.
            let mut raw_info_buf = [0u8; std::mem::size_of::<CharlotteCardInfo>() + 16];
            let misaligned_info = raw_info_buf.as_mut_ptr().add(1) as *mut CharlotteCardInfo;
            assert!(
                charlotte_card_open(
                    c_dir.as_ptr(),
                    c_stem.as_ptr(),
                    c_en.as_ptr(),
                    16,
                    9,
                    misaligned_info,
                    err_buf.as_mut_ptr(),
                    err_buf.len()
                )
                .is_null()
            );

            let ctx = charlotte_card_open(
                c_dir.as_ptr(),
                c_stem.as_ptr(),
                c_en.as_ptr(),
                16,
                9,
                ptr::null_mut(),
                err_buf.as_mut_ptr(),
                err_buf.len(),
            );
            assert!(!ctx.is_null());

            // 4. Misaligned out_ass_utf8 / out_len / out_rgba / inout_rgb / burn pointers.
            let mut raw_ptr_buf = [0u8; 32];
            let bad_ass = raw_ptr_buf.as_mut_ptr().add(1) as *mut *mut std::ffi::c_char;
            let bad_len = raw_ptr_buf.as_mut_ptr().add(9) as *mut usize;
            let mut good_len = 0usize;
            let mut good_ass = ptr::null_mut();
            assert_eq!(
                charlotte_card_generate_text_ass(ctx, bad_ass, &mut good_len),
                CharlotteCardStatus::ErrInvalidArgument
            );
            assert_eq!(
                charlotte_card_generate_text_ass(ctx, &mut good_ass, bad_len),
                CharlotteCardStatus::ErrInvalidArgument
            );

            let mut byte_buf = vec![0u8; 16 * 9 * 4 * 4 + 16];
            let misaligned_f32 = byte_buf.as_mut_ptr().add(1) as *mut f32;
            assert_eq!(
                charlotte_card_render_frame(ctx, 0, misaligned_f32, 16 * 9 * 4),
                CharlotteCardStatus::ErrInvalidArgument
            );
            assert_eq!(
                charlotte_card_composite_frame_rgb(
                    ctx,
                    0,
                    misaligned_f32,
                    16 * 9 * 3,
                    ptr::null(),
                    ptr::null(),
                    0
                ),
                CharlotteCardStatus::ErrInvalidArgument
            );

            // 5. Overlapping inout_rgb and burn buffers rejected (exact + partial overlap).
            let mut shared = vec![0.25f32; 16 * 9 * 3 + 16];
            let other = vec![0.5f32; 16 * 9 * 3];
            assert_eq!(
                charlotte_card_composite_frame_rgb(
                    ctx,
                    0,
                    shared.as_mut_ptr(),
                    16 * 9 * 3,
                    shared.as_ptr(),
                    other.as_ptr(),
                    16 * 9 * 3
                ),
                CharlotteCardStatus::ErrInvalidArgument
            );
            assert_eq!(
                charlotte_card_composite_frame_rgb(
                    ctx,
                    0,
                    shared.as_mut_ptr(),
                    16 * 9 * 3,
                    other.as_ptr(),
                    shared.as_ptr().add(3),
                    16 * 9 * 3
                ),
                CharlotteCardStatus::ErrInvalidArgument
            );
            assert_eq!(
                charlotte_card_composite_frame_rgb(
                    ctx,
                    0,
                    shared.as_mut_ptr(),
                    16 * 9 * 3,
                    misaligned_f32,
                    other.as_ptr(),
                    16 * 9 * 3
                ),
                CharlotteCardStatus::ErrInvalidArgument
            );

            charlotte_card_close(ctx);
        }

        // 6. Zero dimensions rejected in Rust Card API.
        let card = Card::open(&dir, "Cs_Synth").unwrap();
        assert!(card.composite_rgb(0, "EN", 0, 9, &mut [], None).is_err());
        assert!(card.render_rgba(0, "EN", 16, 0, &mut []).is_err());

        // 7. Excessive drawn_at rejected without overflow/OOM.
        let bad_drawn_json = serde_json::json!({
            "first": 0,
            "clamped": ["TestTex"],
            "linear": ["TestTex"],
            "materials": {
                "M": {
                    "keywords": [],
                    "textures": { "_MainTex": "TestTex" },
                    "values": { "_SrcBlendMode": 5.0, "_DstBlendMode": 10.0, "_ColorScaler": 1.0 }
                }
            },
            "frames": [[{
                "shade": [{
                    "port": "ui_base",
                    "material": "M",
                    "time": 0.0,
                    "color": [1.0, 1.0, 1.0],
                    "alpha": 1.0,
                    "drawn_at": 1e12,
                    "corners": [[0.0, 0.0], [2560.0, 0.0], [0.0, 1440.0]]
                }]
            }]],
            "effects": {},
            "card": {
                "placement": [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]],
                "show": 0.0,
                "hide": 100.0,
                "lead": 0.0,
                "fit_at": 0.0,
                "text_blur": 0.0,
                "curves": { "content": [[0.0, 1.0, 0.0, 0.0]], "alpha": {}, "x": {} },
                "languages": { "EN": [] }
            }
        });
        fs::write(
            dir.join("Cs_BadDrawn.json"),
            serde_json::to_vec(&bad_drawn_json).unwrap(),
        )
        .unwrap();
        let bad_card = Card::open(&dir, "Cs_BadDrawn").unwrap();
        let mut rgba = vec![[0.0f32; 4]; 16 * 9];
        assert!(bad_card.render_rgba(0, "EN", 16, 9, &mut rgba).is_err());

        // 8. Unbounded CardText timeline rejected without OOM.
        let huge_text_data = serde_json::from_value(serde_json::json!({
            "placement": [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]],
            "show": 0.0,
            "hide": 1e12,
            "lead": 0.0,
            "fit_at": 0.0,
            "text_blur": 0.0,
            "curves": { "content": [[0.0, 1.0, 0.0, 0.0]], "alpha": {}, "x": {} },
            "languages": { "EN": [] }
        }))
        .unwrap();
        assert!(CardText::new(huge_text_data, HashMap::new()).is_err());

        // 9. Crafted .npz zip bomb (> 128 MiB uncompressed) rejected cleanly without OOM.
        let bomb_path = dir.join("bomb.npz");
        {
            let file = fs::File::create(&bomb_path).unwrap();
            let mut zip = ZipWriter::new(file);
            let opts = SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
            zip.start_file("pixels.npy", opts).unwrap();
            let chunk = vec![0u8; 1024 * 1024];
            for _ in 0..130 {
                zip.write_all(&chunk).unwrap();
            }
            zip.finish().unwrap();
        }
        assert!(read_npz_rgba_mip(&bomb_path, 0).is_err());

        // 10. Wrap::neighbors precision extremes & non-finite coordinates never panic.
        for wrap in [Wrap::Repeat, Wrap::Clamp, Wrap::Mirror] {
            let img = Image::new(vec![[10, 20, 30, 40]; 4], 2, 2, [wrap, wrap], true).unwrap();
            for coord in [
                -1e9f32,
                -1.0,
                -1e-7,
                0.0,
                1.0 - f32::EPSILON,
                1.0,
                1e9,
                f32::INFINITY,
                f32::NEG_INFINITY,
                f32::NAN,
            ] {
                let _ = img.sample_rgba(coord, coord);
            }
        }

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn additive_glow_interleaved_ass_supersampling_and_localized_sprites() {
        let dir = temp_test_dir("interleaved");
        fs::create_dir_all(dir.join("textures")).unwrap();
        let green_px = [0u8, 255, 0, 255].repeat(4);
        let blue_px = [0u8, 0, 255, 255].repeat(4);
        write_npz(
            &dir.join("textures").join("Green.npz"),
            &[("pixels.npy", make_npy(1, "|u1", false, &[2, 2, 4], &green_px))],
        );
        write_npz(
            &dir.join("textures").join("Blue.npz"),
            &[("pixels.npy", make_npy(1, "|u1", false, &[2, 2, 4], &blue_px))],
        );

        let card_json = serde_json::json!({
            "first": 10,
            "clamped": ["Green", "Blue"],
            "linear": ["Green", "Blue"],
            "materials": {
                "MatAdd": {
                    "keywords": [],
                    "textures": { "_MainTex": "Green" },
                    "sprites": {
                        "EN": ["Green", [0.0, 0.0, 0.5, 1.0]],
                        "JP": ["Blue", [0.5, 0.0, 0.5, 1.0]]
                    },
                    "values": {
                        "_SrcBlendMode": 5.0,
                        "_DstBlendMode": 1.0,
                        "_ColorScaler": 1.0
                    }
                }
            },
            "frames": [[
                { "ass": true },
                {
                    "shade": [{
                        "port": "ui_base",
                        "material": "MatAdd",
                        "time": 0.0,
                        "color": [1.0, 1.0, 1.0],
                        "alpha": 0.4,
                        "drawn_at": 18.0,
                        "corners": [[0.0, 0.0], [2560.0, 0.0], [0.0, 1440.0]]
                    }]
                }
            ]],
            "effects": {
                "e": {
                    "outline": { "color": "&H000000&", "alpha": 1.0, "distance": [1.0, -1.0] },
                    "shadow": { "color": "&H000000&", "alpha": 0.0, "distance": [0.0, 0.0] }
                }
            },
            "card": {
                "placement": [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0001, 0.0, 1.0]],
                "show": 0.0,
                "hide": 100.0,
                "lead": 0.0,
                "fit_at": 0.0,
                "text_blur": 0.1,
                "curves": {
                    "content": [[0.0, 1.0, 0.0, 0.0]],
                    "alpha": { "a": [[0.0, 1.0, 0.0, 0.0]] },
                    "x": { "m": [[0.0, 0.0, 0.0, 0.0]] }
                },
                "languages": {
                    "EN": [{
                        "effects": "e",
                        "element": "a",
                        "mover": "m",
                        "rest": [10.0, 20.0],
                        "ink": [1.0, 2.0],
                        "ink_per_shear": 0.5,
                        "size": 24.0,
                        "scale": 1.0,
                        "slant": 0.1,
                        "italic": true,
                        "widen": 1.2,
                        "text": "AB"
                    }],
                    "JP": [{
                        "effects": "e",
                        "element": "a",
                        "mover": "m",
                        "rest": [10.0, 20.0],
                        "ink": [1.0, 2.0],
                        "ink_per_shear": 0.5,
                        "size": 24.0,
                        "scale": 1.0,
                        "slant": 0.0,
                        "italic": false,
                        "widen": 1.0,
                        "text": "あ"
                    }]
                }
            }
        });
        fs::write(dir.join("Cs_Add.json"), serde_json::to_vec(&card_json).unwrap()).unwrap();

        let card = Card::open(&dir, "Cs_Add").unwrap();
        // Perspective placement emits \org, \frz, \frx, \fry, and widen emits \fscx.
        let en_script = card.script("EN").unwrap();
        assert!(en_script.contains("\\frx"));
        assert!(en_script.contains("\\fry"));
        assert!(en_script.contains("\\fscx"));

        // Additive glow (Src=5, Dst=1) has RGB > 0 and A == 0 on left half (EN) and right half (JP).
        let mut rgba_en = vec![[0.0f32; 4]; 16 * 9];
        card.render_rgba(0, "EN", 16, 9, &mut rgba_en).unwrap();
        assert!(approx_eq(rgba_en[4 * 16 + 2][1], 0.4, 1e-5));
        assert!(approx_eq(rgba_en[4 * 16 + 2][3], 0.0, 1e-6));
        assert_eq!(rgba_en[4 * 16 + 12], [0.0, 0.0, 0.0, 0.0]);

        let mut rgba_jp = vec![[0.0f32; 4]; 16 * 9];
        card.render_rgba(0, "JP", 16, 9, &mut rgba_jp).unwrap();
        assert_eq!(rgba_jp[4 * 16 + 2], [0.0, 0.0, 0.0, 0.0]);
        assert!(approx_eq(rgba_jp[4 * 16 + 12][2], 0.4, 1e-5));
        assert!(approx_eq(rgba_jp[4 * 16 + 12][3], 0.0, 1e-6));

        // Interleaved `ass` THEN additive `shade`: text burn happens first, glow adds on top!
        let mut rgb = vec![[0.0f32; 3]; 16 * 9];
        let black = vec![[0.5f32, 0.0, 0.0]; 16 * 9];
        let white = vec![[1.0f32, 0.5, 0.5]; 16 * 9];
        card.composite_rgb(0, "EN", 16, 9, &mut rgb, Some((&black, &white)))
            .unwrap();
        // Left half: burn sets R=0.5, then additive green adds G=0.4 -> [0.5, 0.4, 0.0].
        assert!(approx_eq(rgb[4 * 16 + 2][0], 0.5, 1e-5));
        assert!(approx_eq(rgb[4 * 16 + 2][1], 0.4, 1e-5));
        // Right half: only burn R=0.5.
        assert!(approx_eq(rgb[4 * 16 + 12][0], 0.5, 1e-5));
        assert!(approx_eq(rgb[4 * 16 + 12][1], 0.0, 1e-5));

        let _ = fs::remove_dir_all(&dir);
    }
}
