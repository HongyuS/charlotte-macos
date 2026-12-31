// Charlotte for macOS — Animated Name Card Renderer
// Copyright (C) 2026 Charlotte for macOS contributors
// Derived from The-Steambird/charlotte (GPL-3.0-only)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, version 3 of the License.

//! Screen-space geometry: affine/perspective quads, Spine skeletal meshes,
//! layer rasterization, and 4x supersampled even-odd ring coverage.

use crate::{CardError, Result};

/// The 1440p screen the display list places everything on.
pub const SCREEN: [f64; 2] = [2560.0, 1440.0];

/// A ring region is filled at this many times the frame's size and averaged down.
pub const SUPER: usize = 4;

/// A part of the frame in pixels, up to but not including `bottom` and `right`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Area {
    pub top: usize,
    pub bottom: usize,
    pub left: usize,
    pub right: usize,
}

impl Area {
    pub fn width(&self) -> usize {
        self.right - self.left
    }

    fn pixel_count(&self) -> usize {
        (self.bottom - self.top) * self.width()
    }

    /// The pixels the points span inside this area.
    fn spanned(&self, points: &[[f64; 2]]) -> Option<Self> {
        let span = |axis: usize, first: usize, last: usize| {
            let places = points.iter().map(|point| point[axis]);
            let low = places.clone().fold(f64::INFINITY, f64::min).floor();
            let high = places.fold(f64::NEG_INFINITY, f64::max).ceil();
            (
                low.max(first as f64) as usize,
                high.min(last as f64).max(0.0) as usize,
            )
        };
        let (left, right) = span(0, self.left, self.right);
        let (top, bottom) = span(1, self.top, self.bottom);
        (left < right && top < bottom).then_some(Self {
            top,
            bottom,
            left,
            right,
        })
    }
}

/// Which pixels of an area something covers, and their u, v and alpha.
pub struct Layer {
    pub area: Area,
    pub covered: Vec<bool>,
    pub reads: Vec<[f32; 3]>,
}

impl Layer {
    fn empty(area: Area) -> Self {
        let pixels = area.pixel_count();
        Self {
            area,
            covered: vec![false; pixels],
            reads: vec![[0.0; 3]; pixels],
        }
    }
}

/// The map from the frame to where a point lies between three corners that stand for (0, 0), (1, 0)
/// and (0, 1).
#[derive(Debug, Clone, Copy)]
pub struct CornerMap {
    pub origin: [f64; 2],
    pub inverse: [[f64; 2]; 2],
}

impl CornerMap {
    #[inline(always)]
    pub fn at(&self, x: f64, y: f64) -> (f64, f64) {
        let (x, y) = (x - self.origin[0], y - self.origin[1]);
        let [across, up] = self.inverse;
        (across[0] * x + across[1] * y, up[0] * x + up[1] * y)
    }
}

/// Computes the `CornerMap` for three screen points standing for `(0, 0)`, `(1, 0)`, `(0, 1)`.
pub fn corner_map(corners: [[f64; 2]; 3]) -> Result<CornerMap> {
    let [origin, across, up] = corners;
    let d1 = [across[0] - origin[0], across[1] - origin[1]];
    let d2 = [up[0] - origin[0], up[1] - origin[1]];
    let det = d1[0] * d2[1] - d2[0] * d1[1];
    if det.abs() < 1e-30 || !det.is_finite() {
        return Err(CardError::Render("singular corner map matrix".into()));
    }
    Ok(CornerMap {
        origin,
        inverse: [[d2[1] / det, -d2[0] / det], [-d1[1] / det, d1[0] / det]],
    })
}

/// Solves `A * x = b` via Gaussian elimination with partial pivoting.
fn solve_linear<const N: usize>(mut a: [[f64; N]; N], mut b: [f64; N]) -> Result<[f64; N]> {
    for col in 0..N {
        let mut pivot_row = col;
        let mut max_abs = a[col][col].abs();
        for (row, row_vals) in a.iter().enumerate().skip(col + 1) {
            let v = row_vals[col].abs();
            if v > max_abs {
                max_abs = v;
                pivot_row = row;
            }
        }
        if max_abs < 1e-30 || !max_abs.is_finite() {
            return Err(CardError::Render("singular linear system".into()));
        }
        if pivot_row != col {
            a.swap(col, pivot_row);
            b.swap(col, pivot_row);
        }
        let pivot = a[col][col];
        let pivot_row_vals = a[col];
        for row in (col + 1)..N {
            let factor = a[row][col] / pivot;
            a[row][col] = 0.0;
            for (dst, &src) in a[row][col + 1..].iter_mut().zip(&pivot_row_vals[col + 1..]) {
                *dst -= factor * src;
            }
            b[row] -= factor * b[col];
        }
    }

    let mut x = [0.0; N];
    for row in (0..N).rev() {
        let mut sum = b[row];
        for k in (row + 1)..N {
            sum -= a[row][k] * x[k];
        }
        x[row] = sum / a[row][row];
    }
    Ok(x)
}

/// Inverts a 3x3 matrix via partial-pivoting Gaussian elimination.
pub fn invert_3x3(m: [[f64; 3]; 3]) -> Result<[[f64; 3]; 3]> {
    let c0 = solve_linear(m, [1.0, 0.0, 0.0])?;
    let c1 = solve_linear(m, [0.0, 1.0, 0.0])?;
    let c2 = solve_linear(m, [0.0, 0.0, 1.0])?;
    Ok([
        [c0[0], c1[0], c2[0]],
        [c0[1], c1[1], c2[1]],
        [c0[2], c1[2], c2[2]],
    ])
}

/// The projective map from `(0, 0)`, `(1, 0)`, `(0, 1)`, `(1, 1)` to four screen points.
pub fn square_to_quad(points: [[f64; 2]; 4]) -> Result<[[f64; 3]; 3]> {
    const UV: [[f64; 2]; 4] = [[0.0, 0.0], [1.0, 0.0], [0.0, 1.0], [1.0, 1.0]];
    let mut rows = [[0.0f64; 8]; 8];
    let mut targets = [0.0f64; 8];
    for i in 0..4 {
        let [u, v] = UV[i];
        let [x, y] = points[i];
        rows[2 * i] = [u, v, 1.0, 0.0, 0.0, 0.0, -u * x, -v * x];
        targets[2 * i] = x;
        rows[2 * i + 1] = [0.0, 0.0, 0.0, u, v, 1.0, -u * y, -v * y];
        targets[2 * i + 1] = y;
    }
    let s = solve_linear(rows, targets)?;
    Ok([[s[0], s[1], s[2]], [s[3], s[4], s[5]], [s[6], s[7], 1.0]])
}

/// The corners of a sub-rectangle `[left, bottom, width, height]` inside a 3-corner quad.
pub fn part_of_quad(corners: &[[f64; 2]], part: [f64; 4]) -> Result<Vec<[f64; 2]>> {
    if corners.len() != 3 {
        return Err(CardError::InvalidArgument(format!(
            "localized sprite quad must have 3 corners, got {}",
            corners.len()
        )));
    }
    let [origin, right, up] = [corners[0], corners[1], corners[2]];
    let across = [right[0] - origin[0], right[1] - origin[1]];
    let along = [up[0] - origin[0], up[1] - origin[1]];
    let [left, bottom, width, height] = part;
    let start = [
        origin[0] + left * across[0] + bottom * along[0],
        origin[1] + left * across[1] + bottom * along[1],
    ];
    Ok(vec![
        start,
        [start[0] + width * across[0], start[1] + width * across[1]],
        [start[0] + height * along[0], start[1] + height * along[1]],
    ])
}

struct Quad {
    outline: Vec<[f64; 2]>,
    place: QuadPlace,
}

enum QuadPlace {
    Flat(CornerMap),
    /// The projective map from the frame to the quad's coordinates.
    Perspective([[f64; 3]; 3]),
}

impl Quad {
    fn layer(&self, area: Area) -> Layer {
        let mut layer = Layer::empty(area);
        let mut pixel = 0;
        for row in area.top..area.bottom {
            let y = row as f64 + 0.5;
            for column in area.left..area.right {
                let x = column as f64 + 0.5;
                let (u, v) = match &self.place {
                    QuadPlace::Flat(corner_map) => corner_map.at(x, y),
                    QuadPlace::Perspective(rows) => {
                        let [u, v, depth] = rows.map(|row| row[0] * x + row[1] * y + row[2]);
                        (u / depth, v / depth)
                    }
                };
                if (0.0..=1.0).contains(&u) && (0.0..=1.0).contains(&v) {
                    layer.covered[pixel] = true;
                    layer.reads[pixel] = [u as f32, v as f32, 1.0];
                }
                pixel += 1;
            }
        }
        layer
    }
}

struct Triangle {
    corners: [[f64; 2]; 3],
    /// Which way round the corners go, as 1 or -1.
    turn: f64,
    corner_map: CornerMap,
    /// The u, v and alpha of each corner.
    reads: [[f64; 3]; 3],
}

impl Triangle {
    fn edges(&self) -> [Edge; 3] {
        std::array::from_fn(|index| {
            let (corner, following) = (self.corners[index], self.corners[(index + 1) % 3]);
            // Both triangles on an edge have to work it out from the same end to agree to the last
            // bit.
            if following < corner {
                Edge::new(following, corner, -self.turn)
            } else {
                Edge::new(corner, following, self.turn)
            }
        })
    }
}

/// A triangle's edge. A pixel centered on it counts only for a top or left edge, because two
/// triangles that share the edge would otherwise both draw it.
struct Edge {
    start: [f64; 2],
    across: f64,
    down: f64,
    top_or_left: bool,
}

impl Edge {
    fn new(start: [f64; 2], end: [f64; 2], way: f64) -> Self {
        let (across, down) = (way * (end[0] - start[0]), way * (end[1] - start[1]));
        Self {
            start,
            across,
            down,
            top_or_left: down < 0.0 || (down == 0.0 && across > 0.0),
        }
    }

    #[inline(always)]
    fn holds(&self, x: f64, y: f64) -> bool {
        let side = self.across * (y - self.start[1]) - self.down * (x - self.start[0]);
        side > 0.0 || (side == 0.0 && self.top_or_left)
    }
}

struct Mesh {
    points: Vec<[f64; 2]>,
    triangles: Vec<Triangle>,
}

impl Mesh {
    /// The second layer holds what covers a pixel for the second time and so on, because a GPU
    /// blends every triangle onto the ones before it.
    fn layers(&self, area: Area) -> Vec<Layer> {
        let mut layers: Vec<Layer> = Vec::new();
        for triangle in &self.triangles {
            let Some(span) = area.spanned(&triangle.corners) else {
                continue;
            };
            let edges = triangle.edges();
            let [origin, across, up] = triangle.reads;
            for row in span.top..span.bottom {
                let y = row as f64 + 0.5;
                for column in span.left..span.right {
                    let x = column as f64 + 0.5;
                    if !edges.iter().all(|edge| edge.holds(x, y)) {
                        continue;
                    }
                    let pixel = (row - area.top) * area.width() + column - area.left;
                    let free = layers.iter().position(|layer| !layer.covered[pixel]);
                    let depth = free.unwrap_or_else(|| {
                        layers.push(Layer::empty(area));
                        layers.len() - 1
                    });
                    let (first, second) = triangle.corner_map.at(x, y);
                    layers[depth].covered[pixel] = true;
                    layers[depth].reads[pixel] = std::array::from_fn(|index| {
                        let start = origin[index];
                        let value =
                            start + first * (across[index] - start) + second * (up[index] - start);
                        value as f32
                    });
                }
            }
        }
        layers
    }
}

enum Kind {
    Quad(Quad),
    Mesh(Mesh),
}

/// A quad or a flat mesh in pixels of the frame, or of a grid finer than it.
pub struct Shape {
    kind: Kind,
}

impl Shape {
    /// Builds a quad from 3 screen corners `(0,0),(1,0),(0,1)` (affine) or 4 corners including
    /// `(1,1)` (perspective), scaled from 1440p space by `scale`.
    pub fn quad(corners: &[[f64; 2]], scale: f64) -> Result<Self> {
        match corners {
            &[p0, p1, p2] => {
                let p0 = [p0[0] * scale, p0[1] * scale];
                let p1 = [p1[0] * scale, p1[1] * scale];
                let p2 = [p2[0] * scale, p2[1] * scale];
                let p3 = [p1[0] + p2[0] - p0[0], p1[1] + p2[1] - p0[1]];
                let map = corner_map([p0, p1, p2])?;
                Ok(Self {
                    kind: Kind::Quad(Quad {
                        outline: vec![p0, p1, p2, p3],
                        place: QuadPlace::Flat(map),
                    }),
                })
            }
            &[p0, p1, p2, p3] => {
                let pts = [
                    [p0[0] * scale, p0[1] * scale],
                    [p1[0] * scale, p1[1] * scale],
                    [p2[0] * scale, p2[1] * scale],
                    [p3[0] * scale, p3[1] * scale],
                ];
                let proj = square_to_quad(pts)?;
                let inv = invert_3x3(proj)?;
                Ok(Self {
                    kind: Kind::Quad(Quad {
                        outline: pts.to_vec(),
                        place: QuadPlace::Perspective(inv),
                    }),
                })
            }
            other => Err(CardError::InvalidArgument(format!(
                "quad expects 3 or 4 corners, got {}",
                other.len()
            ))),
        }
    }

    /// Hands over the shape's layers `fine` rows at a time, because that many are averaged into one
    /// row of the frame.
    pub fn each_layer(
        &self,
        height: usize,
        width: usize,
        fine: usize,
        mut blend: impl FnMut(Layer),
    ) {
        for top in (0..height).step_by(fine) {
            let strip = Area {
                top,
                bottom: (top + fine).min(height),
                left: 0,
                right: width,
            };
            self.area_layers(strip).into_iter().for_each(&mut blend);
        }
    }

    /// Computes all layers across the whole frame (used by unit tests and `each_layer`).
    pub fn layers(&self, height: usize, width: usize) -> Vec<Layer> {
        self.area_layers(Area {
            top: 0,
            bottom: height,
            left: 0,
            right: width,
        })
    }

    fn area_layers(&self, within: Area) -> Vec<Layer> {
        match &self.kind {
            Kind::Quad(quad) => within
                .spanned(&quad.outline)
                .map(|area| quad.layer(area))
                .into_iter()
                .collect(),
            Kind::Mesh(mesh) => within
                .spanned(&mesh.points)
                .map(|area| mesh.layers(area))
                .unwrap_or_default(),
        }
    }
}

/// Pre-gathered mesh definition (shared across draws of the same mesh).
pub struct MeshData {
    points: Vec<[f64; 2]>,
    faces: Vec<[usize; 3]>,
    /// Per-face `(u, v, vertex_alpha)` for the three vertices.
    reads: Vec<[[f64; 3]; 3]>,
}

impl MeshData {
    pub fn new(
        points: Vec<[f64; 2]>,
        faces: Vec<[usize; 3]>,
        coords: &[[f64; 2]],
        face_coords: &[[usize; 3]],
        alphas: Option<&[f64]>,
    ) -> Result<Self> {
        if faces.len() != face_coords.len() {
            return Err(CardError::Parse(format!(
                "mesh faces ({}) and face_coords ({}) length mismatch",
                faces.len(),
                face_coords.len()
            )));
        }
        let mut reads = Vec::with_capacity(faces.len());
        for (face, fc) in faces.iter().zip(face_coords) {
            let mut tri_reads = [[0.0f64; 3]; 3];
            for corner in 0..3 {
                let coord = coords.get(fc[corner]).ok_or_else(|| {
                    CardError::Parse(format!("mesh coord index {} out of bounds", fc[corner]))
                })?;
                let alpha = match alphas {
                    Some(a) => *a.get(face[corner]).ok_or_else(|| {
                        CardError::Parse(format!(
                            "mesh alpha index {} out of bounds",
                            face[corner]
                        ))
                    })?,
                    None => 1.0,
                };
                tri_reads[corner] = [coord[0], coord[1], alpha];
            }
            reads.push(tri_reads);
        }
        Ok(Self {
            points,
            faces,
            reads,
        })
    }

    /// Transforms the mesh onto the target frame using `matrix` (2x3) and `scale`.
    /// When `points_override` is `Some`, uses Spine-animated vertex positions instead of static points.
    pub fn shape(
        &self,
        matrix: [[f64; 3]; 2],
        scale: f64,
        points_override: Option<&[[f64; 2]]>,
    ) -> Result<Shape> {
        let m00 = matrix[0][0] * scale;
        let m01 = matrix[0][1] * scale;
        let m02 = matrix[0][2] * scale;
        let m10 = matrix[1][0] * scale;
        let m11 = matrix[1][1] * scale;
        let m12 = matrix[1][2] * scale;

        let src_points = points_override.unwrap_or(&self.points);
        let transformed: Vec<[f64; 2]> = src_points
            .iter()
            .map(|&[px, py]| [px * m00 + py * m01 + m02, px * m10 + py * m11 + m12])
            .collect();

        let mut triangles = Vec::with_capacity(self.faces.len());
        for (face, &reads) in self.faces.iter().zip(&self.reads) {
            let c0 = *transformed.get(face[0]).ok_or_else(|| {
                CardError::Render(format!("mesh point index {} out of bounds", face[0]))
            })?;
            let c1 = *transformed.get(face[1]).ok_or_else(|| {
                CardError::Render(format!("mesh point index {} out of bounds", face[1]))
            })?;
            let c2 = *transformed.get(face[2]).ok_or_else(|| {
                CardError::Render(format!("mesh point index {} out of bounds", face[2]))
            })?;
            let e1 = [c1[0] - c0[0], c1[1] - c0[1]];
            let e2 = [c2[0] - c0[0], c2[1] - c0[1]];
            let area = e1[0] * e2[1] - e1[1] * e2[0];
            // A Spine bone scaled to nothing leaves triangles of no area, and a GPU skips them.
            if area.abs() < 1e-12 {
                continue;
            }
            let turn = if area > 0.0 { 1.0 } else { -1.0 };
            let inverse = [[e2[1] / area, -e2[0] / area], [-e1[1] / area, e1[0] / area]];
            triangles.push(Triangle {
                corners: [c0, c1, c2],
                turn,
                corner_map: CornerMap {
                    origin: c0,
                    inverse,
                },
                reads,
            });
        }

        Ok(Shape {
            kind: Kind::Mesh(Mesh {
                points: transformed,
                triangles,
            }),
        })
    }
}

/// Computes fractional coverage (`height * width` row-major `f32`) of polygons filled even-odd
/// at `SUPER` (4x) supersampling, matching `cards/geometry.py::fill_rings`.
pub fn fill_rings(rings: &[Vec<f64>], width: usize, height: usize, scale: f64) -> Vec<f32> {
    let mut out = vec![0.0f32; height * width];
    if width == 0 || height == 0 || rings.is_empty() {
        return out;
    }

    let tall = height * SUPER;
    let wide = width * SUPER;
    let scale_super = scale * SUPER as f64;

    let mut crossings: Vec<(usize, usize)> = Vec::new();
    let mut min_row = usize::MAX;
    let mut max_row = 0usize;
    let mut min_col = usize::MAX;
    let mut max_col = 0usize;

    for ring in rings {
        let n = ring.len() / 2;
        if n < 2 {
            continue;
        }
        for i in 0..n {
            let next = (i + 1) % n;
            let x0 = ring[2 * i] * scale_super;
            let y0 = ring[2 * i + 1] * scale_super;
            let x1 = ring[2 * next] * scale_super;
            let y1 = ring[2 * next + 1] * scale_super;
            if y0 == y1 {
                continue;
            }
            let (y_min, y_max) = if y0 < y1 { (y0, y1) } else { (y1, y0) };
            let first = ((y_min - 0.5).ceil()).clamp(0.0, tall as f64) as usize;
            let last = ((y_max - 0.5).ceil()).clamp(0.0, tall as f64) as usize;
            if first >= last {
                continue;
            }
            let slope = (x1 - x0) / (y1 - y0);
            for row in first..last {
                let x = x0 + (row as f64 + 0.5 - y0) * slope;
                let col = ((x - 0.5).ceil()).clamp(0.0, wide as f64) as usize;
                crossings.push((row, col));
                if row < min_row {
                    min_row = row;
                }
                if row > max_row {
                    max_row = row;
                }
                if col < min_col {
                    min_col = col;
                }
                if col > max_col {
                    max_col = col;
                }
            }
        }
    }

    if crossings.is_empty() {
        return out;
    }

    let top = (min_row / SUPER) * SUPER;
    let left = (min_col / SUPER) * SUPER;
    let bottom = (max_row + 1).div_ceil(SUPER) * SUPER;
    let right = (max_col.div_ceil(SUPER) * SUPER).min(wide);
    if bottom <= top || right <= left {
        return out;
    }

    let box_h = bottom - top;
    let box_w = right - left;
    let stride = box_w + 1;
    let mut toggles = vec![0u8; box_h * stride];
    for &(row, col) in &crossings {
        toggles[(row - top) * stride + (col - left)] ^= 1;
    }

    let super_area = (SUPER * SUPER) as f32;
    let out_top = top / SUPER;
    let out_left = left / SUPER;
    let out_h = box_h / SUPER;
    let out_w = box_w / SUPER;

    let mut counts = vec![0u8; out_h * out_w];
    for sub_y in 0..box_h {
        let row_toggles = &toggles[sub_y * stride..sub_y * stride + box_w];
        let count_row = &mut counts[(sub_y / SUPER) * out_w..((sub_y / SUPER) + 1) * out_w];
        let mut inside = 0u8;
        for (sub_x, &t) in row_toggles.iter().enumerate() {
            inside ^= t;
            count_row[sub_x / SUPER] += inside;
        }
    }

    for dy in 0..out_h {
        let dst = &mut out[(out_top + dy) * width + out_left..(out_top + dy) * width + out_left + out_w];
        let src = &counts[dy * out_w..(dy + 1) * out_w];
        for (d, &c) in dst.iter_mut().zip(src) {
            *d = c as f32 / super_area;
        }
    }

    out
}
