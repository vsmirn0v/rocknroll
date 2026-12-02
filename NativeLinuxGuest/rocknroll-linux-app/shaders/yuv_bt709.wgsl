// Zero-copy I420 / NV12 -> sRGB WGSL shader preserving BT.601 / BT.709 limited & full ranges
// (parity with docs/color-rendering.md and NativeWindowsGuest D3D11 HLSL renderer).

struct VideoUniforms {
    color_matrix: u32, // 0 = BT.601 limited, 1 = BT.709 limited, 2 = BT.709 full
    is_nv12: u32,      // 0 = planar I420 (tex_y, tex_u, tex_v), 1 = semi-planar NV12 (tex_y, tex_u as RG8)
    _pad0: u32,
    _pad1: u32,
};

@group(0) @binding(0) var<uniform> params: VideoUniforms;
@group(0) @binding(1) var tex_y: texture_2d<f32>;
@group(0) @binding(2) var tex_u: texture_2d<f32>;
@group(0) @binding(3) var tex_v: texture_2d<f32>;
@group(0) @binding(4) var linear_sampler: sampler;

struct VertexOutput {
    @builtin(position) pos: vec4<f32>,
    @location(0) uv: vec2<f32>,
};

@vertex
fn vs_main(@builtin(vertex_index) vid: u32) -> VertexOutput {
    var positions = array<vec2<f32>, 3>(
        vec2<f32>(-1.0, -1.0),
        vec2<f32>(3.0, -1.0),
        vec2<f32>(-1.0, 3.0)
    );
    var uvs = array<vec2<f32>, 3>(
        vec2<f32>(0.0, 1.0),
        vec2<f32>(2.0, 1.0),
        vec2<f32>(0.0, -1.0)
    );
    var out: VertexOutput;
    out.pos = vec4<f32>(positions[vid], 0.0, 1.0);
    out.uv = uvs[vid];
    return out;
}

@fragment
fn fs_main(in: VertexOutput) -> @location(0) vec4<f32> {
    let y_raw = textureSample(tex_y, linear_sampler, in.uv).r;
    var u_raw: f32;
    var v_raw: f32;
    if (params.is_nv12 == 1u) {
        let uv_sample = textureSample(tex_u, linear_sampler, in.uv).rg;
        u_raw = uv_sample.r;
        v_raw = uv_sample.g;
    } else {
        u_raw = textureSample(tex_u, linear_sampler, in.uv).r;
        v_raw = textureSample(tex_v, linear_sampler, in.uv).r;
    }

    var y: f32;
    var u: f32;
    var v: f32;
    if (params.color_matrix == 2u) {
        y = y_raw;
        u = u_raw - 0.5;
        v = v_raw - 0.5;
    } else {
        // Limited video range: Y [16..235], UV [16..240]
        y = clamp((y_raw - 16.0 / 255.0) * (255.0 / 219.0), 0.0, 1.0);
        u = (u_raw - 128.0 / 255.0) * (255.0 / 224.0);
        v = (v_raw - 128.0 / 255.0) * (255.0 / 224.0);
    }

    var rgb: vec3<f32>;
    if (params.color_matrix == 0u) {
        // BT.601
        rgb = vec3<f32>(
            y + 1.402 * v,
            y - 0.344136 * u - 0.714136 * v,
            y + 1.772 * u
        );
    } else {
        // BT.709
        rgb = vec3<f32>(
            y + 1.5748 * v,
            y - 0.187324 * u - 0.468124 * v,
            y + 1.8556 * u
        );
    }

    return vec4<f32>(clamp(rgb, vec3<f32>(0.0), vec3<f32>(1.0)), 1.0);
}
