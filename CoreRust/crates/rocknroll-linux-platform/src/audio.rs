use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AudioBackendKind {
    PipeWirePulse,
    PulseAudio,
    Alsa,
    Synthetic,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum AudioDirection {
    Input,
    Output,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum GuestAudioProfile {
    Speech,
    Music,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AudioProcessingPolicy {
    pub echo_cancellation: bool,
    pub noise_suppression: bool,
    pub auto_gain_control: bool,
}

impl GuestAudioProfile {
    pub fn processing_policy(self) -> AudioProcessingPolicy {
        match self {
            Self::Speech => AudioProcessingPolicy {
                echo_cancellation: true,
                noise_suppression: true,
                auto_gain_control: true,
            },
            Self::Music => AudioProcessingPolicy {
                echo_cancellation: false,
                noise_suppression: false,
                auto_gain_control: false,
            },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LinuxAudioDevice {
    pub id: String,
    pub name: String,
    pub direction: AudioDirection,
    pub is_default: bool,
    pub is_bluetooth_hfp: bool,
    pub sample_rate_hz: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AudioSnapshot {
    pub backend: AudioBackendKind,
    pub inputs: Vec<LinuxAudioDevice>,
    pub outputs: Vec<LinuxAudioDevice>,
    pub active_input_id: Option<String>,
    pub active_output_id: Option<String>,
    pub bluetooth_hfp_warning: Option<String>,
}

/// Echo-free desktop audio sharing plan: captures target sink/app node while excluding
/// Rock'n'Roll's own playback PID/client so remote callers never hear echoed voices.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EchoFreeCapturePlan {
    pub exclude_pid: u32,
    pub exclude_app_name: String,
    pub target_node_id: Option<u32>,
    pub use_pipewire_exclude_rule: bool,
    pub sample_rate_hz: u32,
    pub channels: u16,
}

pub fn build_echo_free_capture_plan(target_node_id: Option<u32>, pipewire_available: bool) -> EchoFreeCapturePlan {
    EchoFreeCapturePlan {
        exclude_pid: std::process::id(),
        exclude_app_name: "RockNRoll".to_string(),
        target_node_id,
        use_pipewire_exclude_rule: pipewire_available,
        sample_rate_hz: 48_000,
        channels: 2,
    }
}

pub fn is_bluetooth_hfp_profile(device_name_or_profile: &str) -> bool {
    let lower = device_name_or_profile.to_ascii_lowercase();
    lower.contains("headset-head-unit")
        || lower.contains("handsfree")
        || lower.contains("hfp")
        || lower.contains("hsp")
}

/// Resolves the active device ID after a hotplug or unplug event, falling back to the
/// system default device when "Follow System Default" is active or the selected device vanished.
pub fn recover_audio_route(
    preferred_id: Option<&str>,
    follow_system_default: bool,
    devices: &[LinuxAudioDevice],
) -> Option<String> {
    if !follow_system_default {
        if let Some(pref) = preferred_id {
            if devices.iter().any(|d| d.id == pref) {
                return Some(pref.to_string());
            }
        }
    }
    devices
        .iter()
        .find(|d| d.is_default)
        .or_else(|| devices.first())
        .map(|d| d.id.clone())
}

#[cfg(target_os = "linux")]
pub fn probe_audio_runtime() -> AudioSnapshot {
    use crate::dlopen::DynLib;

    let has_pw = DynLib::open_any(&["libpipewire-0.3.so.0"]).is_some();
    let has_pulse = DynLib::open_any(&["libpulse.so.0"]).is_some();
    let has_alsa = DynLib::open_any(&["libasound.so.2"]).is_some();

    let backend = if has_pw && has_pulse {
        AudioBackendKind::PipeWirePulse
    } else if has_pulse {
        AudioBackendKind::PulseAudio
    } else if has_alsa {
        AudioBackendKind::Alsa
    } else {
        AudioBackendKind::Synthetic
    };

    let mut inputs = Vec::new();
    let mut outputs = Vec::new();
    let mut hfp_warning = None;

    if let Ok(cards) = std::fs::read_to_string("/proc/asound/cards") {
        for line in cards.lines() {
            let trimmed = line.trim();
            if let Some((idx_part, rest)) = trimmed.split_once('[') {
                let idx = idx_part.trim();
                if idx.chars().all(|c| c.is_ascii_digit()) && !idx.is_empty() {
                    let name = rest.split(']').nth(1).unwrap_or(rest).trim().to_string();
                    let is_hfp = is_bluetooth_hfp_profile(&name);
                    if is_hfp && hfp_warning.is_none() {
                        hfp_warning = Some(
                            "Bluetooth headset is in low-bandwidth HFP/HSP call mode.".to_string(),
                        );
                    }
                    let id = format!("alsa:card:{idx}");
                    inputs.push(LinuxAudioDevice {
                        id: id.clone(),
                        name: name.clone(),
                        direction: AudioDirection::Input,
                        is_default: inputs.is_empty(),
                        is_bluetooth_hfp: is_hfp,
                        sample_rate_hz: 48_000,
                    });
                    outputs.push(LinuxAudioDevice {
                        id,
                        name,
                        direction: AudioDirection::Output,
                        is_default: outputs.is_empty(),
                        is_bluetooth_hfp: is_hfp,
                        sample_rate_hz: 48_000,
                    });
                }
            }
        }
    }

    if inputs.is_empty() {
        inputs.push(LinuxAudioDevice {
            id: "default".into(),
            name: "System Default Microphone".into(),
            direction: AudioDirection::Input,
            is_default: true,
            is_bluetooth_hfp: false,
            sample_rate_hz: 48_000,
        });
    }
    if outputs.is_empty() {
        outputs.push(LinuxAudioDevice {
            id: "default".into(),
            name: "System Default Output".into(),
            direction: AudioDirection::Output,
            is_default: true,
            is_bluetooth_hfp: false,
            sample_rate_hz: 48_000,
        });
    }

    let active_input_id = recover_audio_route(None, true, &inputs);
    let active_output_id = recover_audio_route(None, true, &outputs);

    AudioSnapshot {
        backend,
        inputs,
        outputs,
        active_input_id,
        active_output_id,
        bluetooth_hfp_warning: hfp_warning,
    }
}

#[cfg(not(target_os = "linux"))]
pub fn probe_audio_runtime() -> AudioSnapshot {
    AudioSnapshot {
        backend: AudioBackendKind::Synthetic,
        inputs: Vec::new(),
        outputs: Vec::new(),
        active_input_id: None,
        active_output_id: None,
        bluetooth_hfp_warning: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn route_recovery_falls_back_to_system_default_when_headset_unplugs() {
        let devs = vec![
            LinuxAudioDevice {
                id: "builtin".into(),
                name: "Built-in Audio".into(),
                direction: AudioDirection::Output,
                is_default: true,
                is_bluetooth_hfp: false,
                sample_rate_hz: 48_000,
            },
            LinuxAudioDevice {
                id: "bt".into(),
                name: "Headphones".into(),
                direction: AudioDirection::Output,
                is_default: false,
                is_bluetooth_hfp: true,
                sample_rate_hz: 16_000,
            },
        ];
        assert_eq!(recover_audio_route(Some("removed-usb"), false, &devs).as_deref(), Some("builtin"));
        assert_eq!(recover_audio_route(Some("bt"), true, &devs).as_deref(), Some("builtin"));
        assert_eq!(recover_audio_route(Some("bt"), false, &devs).as_deref(), Some("bt"));
    }

    #[test]
    fn echo_free_capture_excludes_own_pid_and_speech_music_profiles_match() {
        let plan = build_echo_free_capture_plan(Some(42), true);
        assert_eq!(plan.exclude_pid, std::process::id());
        assert!(plan.use_pipewire_exclude_rule);
        assert!(GuestAudioProfile::Speech.processing_policy().echo_cancellation);
        assert!(!GuestAudioProfile::Music.processing_policy().echo_cancellation);
        assert!(is_bluetooth_hfp_profile("bluez_output.AA_BB.headset-head-unit"));
    }
}
