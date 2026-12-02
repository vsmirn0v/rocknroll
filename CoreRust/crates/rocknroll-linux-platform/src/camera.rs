use serde::{Deserialize, Serialize};
use std::path::PathBuf;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct V4l2CameraDevice {
    pub path: PathBuf,
    pub card_name: String,
    pub driver: String,
    pub supports_capture: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CameraBackend {
    KernelV4l2,
    PortalPipeWire,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct I420VideoFrame {
    pub width: u32,
    pub height: u32,
    pub y: Vec<u8>,
    pub u: Vec<u8>,
    pub v: Vec<u8>,
}

/// Converts packed `YUYV` (4:2:2) into planar `I420` (4:2:0) in pure Rust without linking `libv4l2`.
pub fn yuyv_to_i420(yuyv: &[u8], width: u32, height: u32) -> Option<I420VideoFrame> {
    if width == 0 || height == 0 || width % 2 != 0 || height % 2 != 0 {
        return None;
    }
    let w = width as usize;
    let h = height as usize;
    let expected = w.checked_mul(h)?.checked_mul(2)?;
    if yuyv.len() < expected {
        return None;
    }
    let mut y = vec![0u8; w * h];
    let mut u = vec![0u8; (w / 2) * (h / 2)];
    let mut v = vec![0u8; (w / 2) * (h / 2)];

    for row in 0..h {
        let src_row = &yuyv[row * w * 2..(row + 1) * w * 2];
        let y_row = &mut y[row * w..(row + 1) * w];
        for col_pair in 0..(w / 2) {
            let base = col_pair * 4;
            y_row[col_pair * 2] = src_row[base];
            y_row[col_pair * 2 + 1] = src_row[base + 2];
            if row % 2 == 0 {
                let next_row = &yuyv[(row + 1) * w * 2..(row + 2) * w * 2];
                let uv_idx = (row / 2) * (w / 2) + col_pair;
                u[uv_idx] = ((src_row[base + 1] as u16 + next_row[base + 1] as u16) / 2) as u8;
                v[uv_idx] = ((src_row[base + 3] as u16 + next_row[base + 3] as u16) / 2) as u8;
            }
        }
    }
    Some(I420VideoFrame { width, height, y, u, v })
}

/// Converts semi-planar `NV12` into planar `I420` in pure Rust.
pub fn nv12_to_i420(nv12: &[u8], width: u32, height: u32) -> Option<I420VideoFrame> {
    if width == 0 || height == 0 || width % 2 != 0 || height % 2 != 0 {
        return None;
    }
    let w = width as usize;
    let h = height as usize;
    let y_len = w * h;
    let uv_len = y_len / 2;
    if nv12.len() < y_len + uv_len {
        return None;
    }
    let y = nv12[..y_len].to_vec();
    let uv_src = &nv12[y_len..y_len + uv_len];
    let mut u = Vec::with_capacity(uv_len / 2);
    let mut v = Vec::with_capacity(uv_len / 2);
    for pair in uv_src.chunks_exact(2) {
        u.push(pair[0]);
        v.push(pair[1]);
    }
    Some(I420VideoFrame { width, height, y, u, v })
}

#[cfg(target_os = "linux")]
pub fn enumerate_v4l2_cameras() -> Vec<V4l2CameraDevice> {
    // Pure-Rust sysfs + V4L2 VIDIOC_QUERYCAP ioctl probe without linking libv4l2.
    const VIDIOC_QUERYCAP: libc::c_ulong = 0x8068_5600;
    const V4L2_CAP_VIDEO_CAPTURE: u32 = 0x0000_0001;
    const V4L2_CAP_DEVICE_CAPS: u32 = 0x8000_0000;

    #[repr(C)]
    struct V4l2Capability {
        driver: [u8; 16],
        card: [u8; 32],
        bus_info: [u8; 32],
        version: u32,
        capabilities: u32,
        device_caps: u32,
        reserved: [u32; 3],
    }

    let mut out = Vec::new();
    let Ok(entries) = std::fs::read_dir("/sys/class/video4linux") else {
        return out;
    };
    let mut names: Vec<String> = entries
        .filter_map(|e| e.ok())
        .filter_map(|e| e.file_name().into_string().ok())
        .filter(|n| n.starts_with("video"))
        .collect();
    names.sort();

    for name in names {
        let dev_path = PathBuf::from("/dev").join(&name);
        let Ok(c_path) = std::ffi::CString::new(dev_path.to_string_lossy().as_bytes()) else {
            continue;
        };
        let fd = unsafe { libc::open(c_path.as_ptr(), libc::O_RDONLY | libc::O_NONBLOCK) };
        if fd < 0 {
            continue;
        }
        let mut cap = unsafe { std::mem::zeroed::<V4l2Capability>() };
        let rc = unsafe { libc::ioctl(fd, VIDIOC_QUERYCAP as _, &mut cap) };
        unsafe { libc::close(fd) };
        if rc != 0 {
            continue;
        }
        let effective_caps = if (cap.capabilities & V4L2_CAP_DEVICE_CAPS) != 0 {
            cap.device_caps
        } else {
            cap.capabilities
        };
        if (effective_caps & V4L2_CAP_VIDEO_CAPTURE) == 0 {
            continue;
        }
        let card = c_bytes_to_string(&cap.card);
        let driver = c_bytes_to_string(&cap.driver);
        out.push(V4l2CameraDevice {
            path: dev_path,
            card_name: if card.is_empty() { name } else { card },
            driver,
            supports_capture: true,
        });
    }
    out
}

#[cfg(not(target_os = "linux"))]
pub fn enumerate_v4l2_cameras() -> Vec<V4l2CameraDevice> {
    Vec::new()
}

#[cfg(target_os = "linux")]
fn c_bytes_to_string(buf: &[u8]) -> String {
    let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    String::from_utf8_lossy(&buf[..end]).trim().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn converts_yuyv_and_nv12_to_i420_dimensions() {
        let yuyv = vec![128u8; 4 * 4 * 2];
        let i420 = yuyv_to_i420(&yuyv, 4, 4).unwrap();
        assert_eq!(i420.y.len(), 16);
        assert_eq!(i420.u.len(), 4);
        assert_eq!(i420.v.len(), 4);

        let nv12 = vec![64u8; 4 * 4 + 4 * 2];
        let i420_2 = nv12_to_i420(&nv12, 4, 4).unwrap();
        assert_eq!(i420_2.y.len(), 16);
        assert_eq!(i420_2.u.len(), 4);
        assert_eq!(i420_2.v.len(), 4);
    }
}
