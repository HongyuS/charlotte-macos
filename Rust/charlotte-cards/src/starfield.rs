// Charlotte for macOS — Animated Name Card Renderer
// Copyright (C) 2026 Charlotte for macOS contributors
// Derived from The-Steambird/charlotte (GPL-3.0-only)
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, version 3 of the License.

//! `miHoYo/UI/Particle/Freasnal_Screen_Cube` plain pass for BSKT's starfield.

use std::collections::HashMap;
use std::sync::Arc;

use crate::geometry::SCREEN;
use crate::material::Material;
use crate::texture::Image;
use crate::{CardError, Result};

/// A square is worked out directly, because `powf` can miss it by the last bit.
fn power_of(value: f32, power: f32) -> f32 {
    if power == 2.0 {
        value * value
    } else {
        value.powf(power)
    }
}

/// The light of `miHoYo/UI/Particle/Freasnal_Screen_Cube`'s plain pass (BSKT's starfield).
pub struct Starfield {
    screen: Arc<Image>,
    aspect: f64,
    tiling: [f64; 2],
    scroll: [f64; 2],
    /// The grays that the material's empty cube map and shine texture read.
    cube: f32,
    shine: f32,
    /// How far the camera stands in front of the screen's middle, in pixels of the 1440p screen.
    camera: f64,
    lerp: f32,
    brightness: f32,
    color: [f32; 3],
    shine_power: f32,
    shine_brightness: f32,
    fresnel_scale: f64,
    fresnel_power: f64,
    edge: [f64; 3],
    dark: [f64; 3],
}

impl Starfield {
    pub fn new(
        material: &Material,
        unset: &HashMap<String, f32>,
        camera: f64,
    ) -> Result<Self> {
        let gray = |name: &str| {
            unset
                .get(name)
                .copied()
                .ok_or_else(|| CardError::Parse(format!("missing starfield unset gray '{name}'")))
        };
        let edge_brightness = material.single("_FresnalColorBrightness")?;
        Ok(Self {
            screen: material.required_texture("_ScreenTex")?,
            aspect: (SCREEN[0] / SCREEN[1] - 1.0) * material.number("_UseScreenAspect")? + 1.0,
            tiling: [
                material.number("_ScreenTex_UTiling")?,
                material.number("_ScreenTex_VTiling")?,
            ],
            scroll: [
                material.time * material.number("_ScreenTex_USpeed")?,
                material.time * material.number("_ScreenTex_VSpeed")?,
            ],
            cube: gray("_CubeMap")?,
            shine: gray("_ShineTex")?,
            camera,
            lerp: material.single("_CubeScreenLerp")?,
            brightness: material.single("_ColorBrightness")?,
            color: material.color,
            shine_power: material.single("_ShinePower")?,
            shine_brightness: material.single("_ShineBrightness")?,
            fresnel_scale: material.number("_Fresnal_Scale")?,
            fresnel_power: material.number("_Fresnal_Power")?,
            edge: material
                .rgb("_Fresnal_Color")?
                .map(|value| (value * edge_brightness) as f64),
            dark: material.rgb("_FakeDarkColor")?.map(f64::from),
        })
    }

    /// `x` and `y` are the pixel's place on the screen, from 0 to 1 with y up. The light is held to
    /// 1 like the game's 8-bit target.
    pub fn light(&self, x: f64, y: f64) -> [f32; 3] {
        let across = x * self.aspect * self.tiling[0] + self.scroll[0];
        let along = y * self.tiling[1] + self.scroll[1];
        let screen = self.screen.read_rgb(self.screen.spot(across, along));

        let right = (x - 0.5) * SCREEN[0];
        let up = (y - 0.5) * SCREEN[1];
        let distance = (self.camera * self.camera + right * right + up * up).sqrt();
        let facing = self.camera / distance;
        let fresnel = (self.fresnel_scale * (1.0 - facing))
            .max(1e-4)
            .powf(self.fresnel_power);
        std::array::from_fn(|channel| {
            let light = self.cube + self.lerp * (screen[channel] - self.cube);
            let light = light * self.brightness * self.color[channel];
            let shone = power_of(light.max(1e-4), self.shine_power) * self.shine_brightness;
            let light = (light + self.shine * (shone - light)) as f64;
            // The program applies the fresnel twice, to the edge color and to the lerp toward it.
            let light = light + fresnel * (self.edge[channel] * fresnel - light);
            (light * self.dark[channel]).min(1.0) as f32
        })
    }
}
