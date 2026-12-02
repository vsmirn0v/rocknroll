use rocknroll_linux_platform::ed25519::{verify_sha256_and_signature, SignatureVerifyError};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use thiserror::Error;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum OrtExecutionProvider {
    WebGpuVulkan,
    Cuda12Pack,
    Cpu,
}

#[derive(Debug, Error)]
pub enum AsrRuntimeError {
    #[error("CUDA EP pack signature check failed: {0}")]
    Signature(#[from] SignatureVerifyError),
}

pub fn cuda12_pack_dir(data_dir: &Path) -> PathBuf {
    data_dir.join("runtimes").join("ort-cuda12")
}

pub fn has_cuda12_pack(data_dir: &Path) -> bool {
    cuda12_pack_dir(data_dir)
        .join("libonnxruntime_providers_cuda.so")
        .is_file()
}

pub fn select_ort_execution_provider(
    data_dir: &Path,
    vulkan_available: bool,
    on_battery: bool,
    pause_on_battery: bool,
) -> Option<OrtExecutionProvider> {
    if on_battery && pause_on_battery {
        return None;
    }
    if has_cuda12_pack(data_dir) {
        Some(OrtExecutionProvider::Cuda12Pack)
    } else if vulkan_available {
        Some(OrtExecutionProvider::WebGpuVulkan)
    } else {
        Some(OrtExecutionProvider::Cpu)
    }
}

pub fn verify_cuda12_pack(
    archive_bytes: &[u8],
    expected_sha256_hex: &str,
    manifest_bytes: &[u8],
    manifest_sig_hex: &str,
) -> Result<(), AsrRuntimeError> {
    verify_sha256_and_signature(
        archive_bytes,
        expected_sha256_hex,
        manifest_bytes,
        manifest_sig_hex,
    )?;
    Ok(())
}

/// Linearly resamples mono f32 PCM (e.g. 48 kHz WebRTC decoded audio) to 16 kHz for Silero VAD & ASR.
pub fn resample_to_16khz_mono(samples: &[f32], src_rate_hz: u32) -> Vec<f32> {
    if samples.is_empty() || src_rate_hz == 0 {
        return Vec::new();
    }
    if src_rate_hz == 16_000 {
        return samples.to_vec();
    }
    let out_len = ((samples.len() as u64 * 16_000) / src_rate_hz as u64).max(1) as usize;
    let ratio = src_rate_hz as f64 / 16_000.0;
    let mut out = Vec::with_capacity(out_len);
    for i in 0..out_len {
        let pos = i as f64 * ratio;
        let idx = pos.floor() as usize;
        let frac = (pos - idx as f64) as f32;
        let a = samples[idx.min(samples.len() - 1)];
        let b = samples[(idx + 1).min(samples.len() - 1)];
        out.push(a + (b - a) * frac);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn resamples_48k_to_16k_and_respects_battery_pause() {
        let pcm48 = vec![0.25f32; 480];
        let pcm16 = resample_to_16khz_mono(&pcm48, 48_000);
        assert_eq!(pcm16.len(), 160);

        let dir = tempdir().unwrap();
        assert_eq!(
            select_ort_execution_provider(dir.path(), true, true, true),
            None
        );
        assert_eq!(
            select_ort_execution_provider(dir.path(), true, false, true),
            Some(OrtExecutionProvider::WebGpuVulkan)
        );
        assert_eq!(
            select_ort_execution_provider(dir.path(), false, false, true),
            Some(OrtExecutionProvider::Cpu)
        );
    }
}
