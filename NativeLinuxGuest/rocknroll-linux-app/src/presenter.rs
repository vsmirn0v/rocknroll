use crate::video_widget::{DecodedVideoFrame, PlanarFrameData, VideoColorMatrix};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum PresenterLayout {
    Cutout,
    Card,
    Beside,
    Instrument,
}

impl PresenterLayout {
    pub const ALL: [PresenterLayout; 4] = [
        PresenterLayout::Cutout,
        PresenterLayout::Card,
        PresenterLayout::Beside,
        PresenterLayout::Instrument,
    ];

    pub fn label(self) -> &'static str {
        match self {
            Self::Cutout => "Cutout",
            Self::Card => "Card",
            Self::Beside => "Side-by-Side",
            Self::Instrument => "Instrument",
        }
    }
}

impl std::fmt::Display for PresenterLayout {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.label())
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct InkStroke {
    pub points: Vec<(f32, f32)>,
    pub color: [u8; 4],
    pub thickness: f32,
}

#[allow(dead_code)]
#[derive(Debug, Clone)]
pub struct PresenterState {
    pub enabled: bool,
    pub layout: PresenterLayout,
    pub background_rgb: [u8; 3],
    pub crop_aspect_16_9: bool,
    pub strokes: Vec<InkStroke>,
    pub redo_stack: Vec<InkStroke>,
    pub generation: u64,
}

impl Default for PresenterState {
    fn default() -> Self {
        Self {
            enabled: false,
            layout: PresenterLayout::Beside,
            background_rgb: [18, 24, 38],
            crop_aspect_16_9: true,
            strokes: Vec::new(),
            redo_stack: Vec::new(),
            generation: 0,
        }
    }
}

impl PresenterState {
    pub fn add_stroke(&mut self, stroke: InkStroke) {
        self.strokes.push(stroke);
        self.redo_stack.clear();
        self.generation += 1;
    }

    pub fn undo(&mut self) -> bool {
        if let Some(stroke) = self.strokes.pop() {
            self.redo_stack.push(stroke);
            self.generation += 1;
            true
        } else {
            false
        }
    }

    pub fn redo(&mut self) -> bool {
        if let Some(stroke) = self.redo_stack.pop() {
            self.strokes.push(stroke);
            self.generation += 1;
            true
        } else {
            false
        }
    }

    pub fn clear_ink(&mut self) {
        if !self.strokes.is_empty() || !self.redo_stack.is_empty() {
            self.strokes.clear();
            self.redo_stack.clear();
            self.generation += 1;
        }
    }

    /// Composes an off-screen RGBA frame (suitable for live preview or I420 publish).
    pub fn compose_rgba(&self, width: u32, height: u32) -> Vec<u8> {
        let w = (width.max(16) & !1) as usize;
        let h = (height.max(16) & !1) as usize;
        let mut rgba = vec![0u8; w * h * 4];
        let [bg_r, bg_g, bg_b] = self.background_rgb;

        for row in 0..h {
            for col in 0..w {
                let idx = (row * w + col) * 4;
                rgba[idx] = bg_r;
                rgba[idx + 1] = bg_g;
                rgba[idx + 2] = bg_b;
                rgba[idx + 3] = 255;
            }
        }

        // Draw layout regions (slide / desktop content + camera PIP overlay)
        match self.layout {
            PresenterLayout::Cutout | PresenterLayout::Card => {
                draw_rect(&mut rgba, w, h, w / 16, h / 12, w * 7 / 8, h * 5 / 6, [30, 41, 59, 255]);
                draw_rect(
                    &mut rgba,
                    w,
                    h,
                    w * 3 / 4 - 16,
                    h * 2 / 3 - 12,
                    w / 4,
                    h / 4,
                    [79, 70, 229, 255],
                );
            }
            PresenterLayout::Beside => {
                draw_rect(&mut rgba, w, h, 8, h / 8, w * 2 / 3 - 16, h * 3 / 4, [30, 41, 59, 255]);
                draw_rect(
                    &mut rgba,
                    w,
                    h,
                    w * 2 / 3 + 4,
                    h / 8,
                    w / 3 - 12,
                    h * 3 / 4,
                    [67, 56, 202, 255],
                );
            }
            PresenterLayout::Instrument => {
                draw_rect(&mut rgba, w, h, 8, 8, w - 16, h - 16, [24, 34, 48, 255]);
                draw_rect(&mut rgba, w, h, w - w / 5 - 12, 16, w / 5, h / 5, [16, 185, 129, 255]);
            }
        }

        // Rasterize normalized ink strokes
        for stroke in &self.strokes {
            let radius = (stroke.thickness as usize).max(1);
            for &(nx, ny) in &stroke.points {
                let cx = ((nx.clamp(0.0, 1.0)) * (w.saturating_sub(1) as f32)) as isize;
                let cy = ((ny.clamp(0.0, 1.0)) * (h.saturating_sub(1) as f32)) as isize;
                for dy in -(radius as isize)..=(radius as isize) {
                    for dx in -(radius as isize)..=(radius as isize) {
                        let px = cx + dx;
                        let py = cy + dy;
                        if px >= 0 && px < w as isize && py >= 0 && py < h as isize {
                            let idx = (py as usize * w + px as usize) * 4;
                            rgba[idx..idx + 4].copy_from_slice(&stroke.color);
                        }
                    }
                }
            }
        }
        rgba
    }

    pub fn compose_i420(&self, width: u32, height: u32) -> DecodedVideoFrame {
        let w = width.max(16) & !1;
        let h = height.max(16) & !1;
        let rgba = self.compose_rgba(w, h);
        rgba_to_i420("presenter-self", &rgba, w, h, self.generation)
    }
}

fn draw_rect(
    rgba: &mut [u8],
    canvas_w: usize,
    canvas_h: usize,
    x: usize,
    y: usize,
    rw: usize,
    rh: usize,
    color: [u8; 4],
) {
    let x_end = (x + rw).min(canvas_w);
    let y_end = (y + rh).min(canvas_h);
    for row in y..y_end {
        for col in x..x_end {
            let idx = (row * canvas_w + col) * 4;
            rgba[idx..idx + 4].copy_from_slice(&color);
        }
    }
}

pub fn rgba_to_i420(
    participant_id: &str,
    rgba: &[u8],
    width: u32,
    height: u32,
    generation: u64,
) -> DecodedVideoFrame {
    let w = (width & !1) as usize;
    let h = (height & !1) as usize;
    let cw = w / 2;
    let ch = h / 2;
    let mut y_plane = vec![16u8; w * h];
    let mut u_plane = vec![128u8; cw * ch];
    let mut v_plane = vec![128u8; cw * ch];

    for row in 0..h {
        for col in 0..w {
            let px = (row * w + col) * 4;
            let r = rgba.get(px).copied().unwrap_or(0) as f32;
            let g = rgba.get(px + 1).copied().unwrap_or(0) as f32;
            let b = rgba.get(px + 2).copied().unwrap_or(0) as f32;
            // BT.709 limited luma/chroma
            let y = (16.0 + 0.183 * r + 0.614 * g + 0.062 * b).clamp(16.0, 235.0) as u8;
            y_plane[row * w + col] = y;
            if row % 2 == 0 && col % 2 == 0 {
                let u = (128.0 - 0.101 * r - 0.339 * g + 0.439 * b).clamp(16.0, 240.0) as u8;
                let v = (128.0 + 0.439 * r - 0.399 * g - 0.040 * b).clamp(16.0, 240.0) as u8;
                u_plane[(row / 2) * cw + (col / 2)] = u;
                v_plane[(row / 2) * cw + (col / 2)] = v;
            }
        }
    }

    DecodedVideoFrame {
        participant_id: participant_id.into(),
        width: w as u32,
        height: h as u32,
        color_matrix: VideoColorMatrix::Bt709Limited,
        data: PlanarFrameData::I420 {
            y: y_plane,
            u: u_plane,
            v: v_plane,
        },
        generation,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn presenter_compositor_supports_layouts_undo_redo_and_i420() {
        let mut state = PresenterState::default();
        assert_eq!(state.layout, PresenterLayout::Beside);
        state.add_stroke(InkStroke {
            points: vec![(0.25, 0.25), (0.5, 0.5)],
            color: [255, 80, 80, 255],
            thickness: 2.0,
        });
        assert_eq!(state.strokes.len(), 1);
        assert!(state.undo());
        assert_eq!(state.strokes.len(), 0);
        assert!(state.redo());
        assert_eq!(state.strokes.len(), 1);

        state.layout = PresenterLayout::Cutout;
        let frame = state.compose_i420(160, 90);
        assert_eq!((frame.width, frame.height), (160, 90));
        match frame.data {
            PlanarFrameData::I420 { y, u, v } => {
                assert_eq!(y.len(), 160 * 90);
                assert_eq!(u.len(), 80 * 45);
                assert_eq!(v.len(), 80 * 45);
            }
            _ => panic!("expected I420"),
        }
    }
}
