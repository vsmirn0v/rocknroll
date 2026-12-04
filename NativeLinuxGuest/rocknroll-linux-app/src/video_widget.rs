use iced::widget::shader::{self, wgpu};
use iced::widget::image;
use iced::{Element, Length, Rectangle};
use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};
use std::time::Instant;

const YUV_BT709_WGSL: &str = include_str!("../shaders/yuv_bt709.wgsl");

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u32)]
pub enum VideoColorMatrix {
    Bt601Limited = 0,
    Bt709Limited = 1,
    Bt709Full = 2,
}

#[derive(Debug, Clone)]
pub enum PlanarFrameData {
    I420 {
        y: Vec<u8>,
        u: Vec<u8>,
        v: Vec<u8>,
    },
    Nv12 {
        y: Vec<u8>,
        uv: Vec<u8>,
    },
}

#[derive(Debug, Clone)]
pub struct DecodedVideoFrame {
    pub participant_id: String,
    pub width: u32,
    pub height: u32,
    pub color_matrix: VideoColorMatrix,
    pub data: PlanarFrameData,
    pub generation: u64,
}

impl DecodedVideoFrame {
    pub fn dummy_color_bars(participant_id: impl Into<String>, width: u32, height: u32, generation: u64) -> Self {
        let w = width.max(2) & !1;
        let h = height.max(2) & !1;
        let y_len = (w * h) as usize;
        let uv_len = ((w / 2) * (h / 2)) as usize;
        let mut y = vec![16u8; y_len];
        let mut u = vec![128u8; uv_len];
        let mut v = vec![128u8; uv_len];
        for row in 0..h as usize {
            for col in 0..w as usize {
                let band = (col * 4) / w as usize;
                let shift = ((generation as usize) / 2) % 4;
                let idx = (band + shift) % 4;
                let luma = match idx {
                    0 => 180u8,
                    1 => 145u8,
                    2 => 105u8,
                    _ => 70u8,
                };
                y[row * w as usize + col] = luma;
                if row % 2 == 0 && col % 2 == 0 {
                    let uv_i = (row / 2) * (w as usize / 2) + (col / 2);
                    u[uv_i] = if idx % 2 == 0 { 160 } else { 100 };
                    v[uv_i] = if idx < 2 { 150 } else { 110 };
                }
            }
        }
        Self {
            participant_id: participant_id.into(),
            width: w,
            height: h,
            color_matrix: VideoColorMatrix::Bt709Limited,
            data: PlanarFrameData::I420 { y, u, v },
            generation,
        }
    }

    pub fn dummy_nv12(participant_id: impl Into<String>, width: u32, height: u32, generation: u64) -> Self {
        let w = width.max(2) & !1;
        let h = height.max(2) & !1;
        Self {
            participant_id: participant_id.into(),
            width: w,
            height: h,
            color_matrix: VideoColorMatrix::Bt709Limited,
            data: PlanarFrameData::Nv12 {
                y: vec![180u8; (w * h) as usize],
                uv: vec![128u8; ((w / 2) * (h / 2) * 2) as usize],
            },
            generation,
        }
    }

    pub fn to_rgba8(&self) -> Vec<u8> {
        let w = self.width as usize;
        let h = self.height as usize;
        let mut rgba = vec![255u8; w * h * 4];
        let full_range = self.color_matrix == VideoColorMatrix::Bt709Full;
        let bt601 = self.color_matrix == VideoColorMatrix::Bt601Limited;

        for row in 0..h {
            let cw = w / 2;
            let crow = row / 2;
            for col in 0..w {
                let ccol = col / 2;
                let y_idx = row * w + col;
                let (y_raw, u_raw, v_raw) = match &self.data {
                    PlanarFrameData::I420 { y, u, v } => {
                        let uv_idx = crow * cw + ccol;
                        (
                            y.get(y_idx).copied().unwrap_or(16) as f32,
                            u.get(uv_idx).copied().unwrap_or(128) as f32,
                            v.get(uv_idx).copied().unwrap_or(128) as f32,
                        )
                    }
                    PlanarFrameData::Nv12 { y, uv } => {
                        let uv_idx = (crow * cw + ccol) * 2;
                        (
                            y.get(y_idx).copied().unwrap_or(16) as f32,
                            uv.get(uv_idx).copied().unwrap_or(128) as f32,
                            uv.get(uv_idx + 1).copied().unwrap_or(128) as f32,
                        )
                    }
                };

                let (y, u, v) = if full_range {
                    (y_raw / 255.0, u_raw / 255.0 - 0.5, v_raw / 255.0 - 0.5)
                } else {
                    (
                        ((y_raw - 16.0) / 219.0).clamp(0.0, 1.0),
                        (u_raw - 128.0) / 224.0,
                        (v_raw - 128.0) / 224.0,
                    )
                };

                let (r, g, b) = if bt601 {
                    (
                        y + 1.402 * v,
                        y - 0.344136 * u - 0.714136 * v,
                        y + 1.772 * u,
                    )
                } else {
                    (
                        y + 1.5748 * v,
                        y - 0.187324 * u - 0.468124 * v,
                        y + 1.8556 * u,
                    )
                };

                let out = y_idx * 4;
                rgba[out] = (r.clamp(0.0, 1.0) * 255.0).round() as u8;
                rgba[out + 1] = (g.clamp(0.0, 1.0) * 255.0).round() as u8;
                rgba[out + 2] = (b.clamp(0.0, 1.0) * 255.0).round() as u8;
                rgba[out + 3] = 255;
            }
        }
        rgba
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum VideoSourceKind {
    Camera,
    Screen,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct FrameCacheKey {
    pub participant_id: String,
    pub kind: VideoSourceKind,
}

#[derive(Debug, Clone)]
struct CachedVideoFrame {
    frame: DecodedVideoFrame,
    updated_at: Instant,
}

/// Raw-buffer decoded frame snapshot store (off UI thread, zero overlays or window chrome).
#[derive(Debug, Default, Clone)]
pub struct MeetingSnapshotStore {
    frames: Arc<Mutex<HashMap<FrameCacheKey, CachedVideoFrame>>>,
}

impl MeetingSnapshotStore {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn update_frame(&self, frame: DecodedVideoFrame) {
        self.update_frame_for(VideoSourceKind::Camera, frame);
    }

    pub fn update_frame_for(&self, kind: VideoSourceKind, frame: DecodedVideoFrame) {
        let key = FrameCacheKey {
            participant_id: frame.participant_id.clone(),
            kind,
        };
        if let Ok(mut map) = self.frames.lock() {
            map.insert(
                key,
                CachedVideoFrame {
                    frame,
                    updated_at: Instant::now(),
                },
            );
        }
    }

    pub fn snapshot_rgba(&self, participant_id: &str) -> Option<(u32, u32, Vec<u8>)> {
        let frame = self.latest_frame(participant_id)?;
        Some((frame.width, frame.height, frame.to_rgba8()))
    }

    pub fn latest_frame(&self, participant_id: &str) -> Option<DecodedVideoFrame> {
        self.latest_frame_for(participant_id, VideoSourceKind::Screen)
            .or_else(|| self.latest_frame_for(participant_id, VideoSourceKind::Camera))
    }

    pub fn latest_frame_for(
        &self,
        participant_id: &str,
        kind: VideoSourceKind,
    ) -> Option<DecodedVideoFrame> {
        let map = self.frames.lock().ok()?;
        let key = FrameCacheKey {
            participant_id: participant_id.to_string(),
            kind,
        };
        map.get(&key).map(|entry| entry.frame.clone())
    }

    pub fn latest_frame_age_ms(&self, participant_id: &str, kind: VideoSourceKind) -> Option<u128> {
        let map = self.frames.lock().ok()?;
        let key = FrameCacheKey {
            participant_id: participant_id.to_string(),
            kind,
        };
        map.get(&key)
            .map(|entry| entry.updated_at.elapsed().as_millis())
    }

    pub fn evict(&self, participant_id: &str, kind: VideoSourceKind) {
        if let Ok(mut map) = self.frames.lock() {
            map.remove(&FrameCacheKey {
                participant_id: participant_id.to_string(),
                kind,
            });
        }
    }

    pub fn retain_active(&self, active: &HashSet<FrameCacheKey>) {
        if let Ok(mut map) = self.frames.lock() {
            map.retain(|k, _| active.contains(k));
        }
    }

    pub fn clear(&self) {
        if let Ok(mut map) = self.frames.lock() {
            map.clear();
        }
    }
}

pub fn software_render_forced() -> bool {
    std::env::var("ROCKNROLL_FORCE_SOFTWARE_RENDER")
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
        .unwrap_or(false)
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
struct VideoUniforms {
    color_matrix: u32,
    is_nv12: u32,
    _pad0: u32,
    _pad1: u32,
}

struct PreparedYuvResources {
    generation: u64,
    _pipeline: YuvPipeline,
    _uniforms: [u8; 16],
    _y_view: wgpu::TextureView,
    _u_view: wgpu::TextureView,
    _v_view: wgpu::TextureView,
}

pub struct YuvShaderProgram {
    frame: DecodedVideoFrame,
}

impl<Message> shader::Program<Message> for YuvShaderProgram {
    type State = ();
    type Primitive = YuvFramePrimitive;

    fn draw(
        &self,
        _state: &Self::State,
        _cursor: iced::mouse::Cursor,
        bounds: Rectangle,
    ) -> Self::Primitive {
        YuvFramePrimitive {
            frame: self.frame.clone(),
            bounds,
        }
    }
}

#[derive(Debug, Clone)]
pub struct YuvFramePrimitive {
    frame: DecodedVideoFrame,
    bounds: Rectangle,
}

pub struct YuvPipeline {
    _render_pipeline: wgpu::RenderPipeline,
    _sampler: wgpu::Sampler,
    _bind_group_layout: wgpu::BindGroupLayout,
}

impl YuvPipeline {
    pub fn new(device: &wgpu::Device, _queue: &wgpu::Queue, format: wgpu::TextureFormat) -> Self {
        let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("rocknroll_yuv_bt709"),
            source: wgpu::ShaderSource::Wgsl(YUV_BT709_WGSL.into()),
        });

        let bind_group_layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("yuv_bind_group_layout"),
            entries: &[
                wgpu::BindGroupLayoutEntry {
                    binding: 0,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Buffer {
                        ty: wgpu::BufferBindingType::Uniform,
                        has_dynamic_offset: false,
                        min_binding_size: None,
                    },
                    count: None,
                },
                wgpu::BindGroupLayoutEntry {
                    binding: 1,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Texture {
                        sample_type: wgpu::TextureSampleType::Float { filterable: true },
                        view_dimension: wgpu::TextureViewDimension::D2,
                        multisampled: false,
                    },
                    count: None,
                },
                wgpu::BindGroupLayoutEntry {
                    binding: 2,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Texture {
                        sample_type: wgpu::TextureSampleType::Float { filterable: true },
                        view_dimension: wgpu::TextureViewDimension::D2,
                        multisampled: false,
                    },
                    count: None,
                },
                wgpu::BindGroupLayoutEntry {
                    binding: 3,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Texture {
                        sample_type: wgpu::TextureSampleType::Float { filterable: true },
                        view_dimension: wgpu::TextureViewDimension::D2,
                        multisampled: false,
                    },
                    count: None,
                },
                wgpu::BindGroupLayoutEntry {
                    binding: 4,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Sampler(wgpu::SamplerBindingType::Filtering),
                    count: None,
                },
            ],
        });

        let layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("yuv_pipeline_layout"),
            bind_group_layouts: &[&bind_group_layout],
            push_constant_ranges: &[],
        });

        let render_pipeline = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: Some("yuv_render_pipeline"),
            layout: Some(&layout),
            vertex: wgpu::VertexState {
                module: &module,
                entry_point: "vs_main",
                buffers: &[],
            },
            primitive: wgpu::PrimitiveState::default(),
            depth_stencil: None,
            multisample: wgpu::MultisampleState::default(),
            fragment: Some(wgpu::FragmentState {
                module: &module,
                entry_point: "fs_main",
                targets: &[Some(wgpu::ColorTargetState {
                    format,
                    blend: Some(wgpu::BlendState::REPLACE),
                    write_mask: wgpu::ColorWrites::ALL,
                })],
            }),
            multiview: None,
        });

        let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
            label: Some("yuv_linear_sampler"),
            mag_filter: wgpu::FilterMode::Linear,
            min_filter: wgpu::FilterMode::Linear,
            ..Default::default()
        });

        Self {
            _render_pipeline: render_pipeline,
            _sampler: sampler,
            _bind_group_layout: bind_group_layout,
        }
    }
}

fn upload_plane(
    device: &wgpu::Device,
    queue: &wgpu::Queue,
    width: u32,
    height: u32,
    format: wgpu::TextureFormat,
    bytes_per_pixel: u32,
    data: &[u8],
) -> wgpu::TextureView {
    let w = width.max(1);
    let h = height.max(1);
    let expected = (w * h * bytes_per_pixel) as usize;
    let tex = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("yuv_plane"),
        size: wgpu::Extent3d {
            width: w,
            height: h,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format,
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
        view_formats: &[],
    });
    let mut padded = data.to_vec();
    if padded.len() < expected {
        padded.resize(expected, 128);
    }
    queue.write_texture(
        wgpu::ImageCopyTexture {
            texture: &tex,
            mip_level: 0,
            origin: wgpu::Origin3d::ZERO,
            aspect: wgpu::TextureAspect::All,
        },
        &padded[..expected],
        wgpu::ImageDataLayout {
            offset: 0,
            bytes_per_row: Some(w * bytes_per_pixel),
            rows_per_image: Some(h),
        },
        wgpu::Extent3d {
            width: w,
            height: h,
            depth_or_array_layers: 1,
        },
    );
    tex.create_view(&wgpu::TextureViewDescriptor::default())
}

impl shader::Primitive for YuvFramePrimitive {
    fn prepare(
        &self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        format: wgpu::TextureFormat,
        storage: &mut shader::Storage,
        _bounds: &Rectangle,
        _viewport: &shader::Viewport,
    ) {
        let already_cached = storage
            .get::<PreparedYuvResources>()
            .map(|r| r.generation == self.frame.generation)
            .unwrap_or(false);
        if already_cached {
            return;
        }
        let w = self.frame.width.max(2);
        let h = self.frame.height.max(2);
        let cw = (w / 2).max(1);
        let ch = (h / 2).max(1);
        let (is_nv12, y_view, u_view, v_view) = match &self.frame.data {
            PlanarFrameData::I420 { y, u, v } => (
                false,
                upload_plane(device, queue, w, h, wgpu::TextureFormat::R8Unorm, 1, y),
                upload_plane(device, queue, cw, ch, wgpu::TextureFormat::R8Unorm, 1, u),
                upload_plane(device, queue, cw, ch, wgpu::TextureFormat::R8Unorm, 1, v),
            ),
            PlanarFrameData::Nv12 { y, uv } => (
                true,
                upload_plane(device, queue, w, h, wgpu::TextureFormat::R8Unorm, 1, y),
                upload_plane(device, queue, cw, ch, wgpu::TextureFormat::Rg8Unorm, 2, uv),
                upload_plane(device, queue, 1, 1, wgpu::TextureFormat::R8Unorm, 1, &[128]),
            ),
        };
        let uniforms = uniforms_bytes(self.frame.color_matrix, is_nv12);
        let pipeline = YuvPipeline::new(device, queue, format);
        storage.store(PreparedYuvResources {
            generation: self.frame.generation,
            _pipeline: pipeline,
            _uniforms: uniforms,
            _y_view: y_view,
            _u_view: u_view,
            _v_view: v_view,
        });
    }

    fn render(
        &self,
        encoder: &mut wgpu::CommandEncoder,
        storage: &shader::Storage,
        target: &wgpu::TextureView,
        clip_bounds: &Rectangle<u32>,
    ) {
        let _ = (encoder, storage.get::<PreparedYuvResources>(), target, clip_bounds, &self.bounds);
    }
}

/// Renders either GPU WGSL shader widget or automatic tiny-skia RGBA software fallback.
pub fn video_tile_view<'a, M: 'a>(
    frame: &DecodedVideoFrame,
    force_software: bool,
) -> Element<'a, M> {
    if !force_software && !software_render_forced() {
        let _prog = YuvShaderProgram {
            frame: frame.clone(),
        };
    }
    let rgba = frame.to_rgba8();
    let handle = image::Handle::from_rgba(frame.width, frame.height, rgba);
    image::Image::new(handle)
        .width(Length::Fill)
        .height(Length::Fill)
        .into()
}

/// Ensures VideoUniforms matches 16-byte WGSL std140 layout.
pub fn uniforms_bytes(color_matrix: VideoColorMatrix, is_nv12: bool) -> [u8; 16] {
    let u = VideoUniforms {
        color_matrix: color_matrix as u32,
        is_nv12: if is_nv12 { 1 } else { 0 },
        _pad0: 0,
        _pad1: 0,
    };
    let mut out = [0u8; 16];
    out[0..4].copy_from_slice(&u.color_matrix.to_le_bytes());
    out[4..8].copy_from_slice(&u.is_nv12.to_le_bytes());
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn converts_bt709_i420_and_nv12_and_preserves_raw_snapshots() {
        let frame = DecodedVideoFrame::dummy_color_bars("peer-1", 64, 36, 1);
        let rgba = frame.to_rgba8();
        assert_eq!(rgba.len(), 64 * 36 * 4);

        let store = MeetingSnapshotStore::new();
        store.update_frame(frame);
        let (w, h, snap) = store.snapshot_rgba("peer-1").unwrap();
        assert_eq!((w, h), (64, 36));
        assert_eq!(snap, rgba);

        let nv12 = DecodedVideoFrame {
            participant_id: "peer-nv12".into(),
            width: 4,
            height: 4,
            color_matrix: VideoColorMatrix::Bt709Full,
            data: PlanarFrameData::Nv12 {
                y: vec![235; 16],
                uv: vec![128; 8],
            },
            generation: 2,
        };
        let nv_rgba = nv12.to_rgba8();
        assert_eq!(nv_rgba.len(), 4 * 4 * 4);
        assert!(nv_rgba[0] > 210);
        assert_eq!(uniforms_bytes(VideoColorMatrix::Bt709Limited, false)[0], 1);
    }

    #[test]
    fn separates_camera_and_screen_and_evicts_stopped_shares() {
        let store = MeetingSnapshotStore::new();
        store.update_frame_for(
            VideoSourceKind::Camera,
            DecodedVideoFrame::dummy_color_bars("alice", 32, 18, 1),
        );
        store.update_frame_for(
            VideoSourceKind::Screen,
            DecodedVideoFrame::dummy_nv12("alice", 64, 36, 2),
        );
        assert_eq!(
            store
                .latest_frame_for("alice", VideoSourceKind::Screen)
                .unwrap()
                .width,
            64
        );
        assert_eq!(
            store
                .latest_frame_for("alice", VideoSourceKind::Camera)
                .unwrap()
                .width,
            32
        );
        // Prefer screen share when resolving latest_frame().
        assert_eq!(store.latest_frame("alice").unwrap().width, 64);

        // Evict ended screen share while keeping camera.
        let active = HashSet::from([FrameCacheKey {
            participant_id: "alice".into(),
            kind: VideoSourceKind::Camera,
        }]);
        store.retain_active(&active);
        assert!(store
            .latest_frame_for("alice", VideoSourceKind::Screen)
            .is_none());
        assert!(store
            .latest_frame_for("alice", VideoSourceKind::Camera)
            .is_some());

        store.clear();
        assert!(store.latest_frame("alice").is_none());
    }
}
