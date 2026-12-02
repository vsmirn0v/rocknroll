use serde::{Deserialize, Serialize};
use std::path::PathBuf;

pub const TELEPHONY_USAGE_PAGE: u16 = 0x0B;
pub const USAGE_HOOK_SWITCH: u16 = 0x20;
pub const USAGE_PHONE_MUTE: u16 = 0x2F;
pub const TELEPHONY_LED_USAGE_PAGE: u16 = 0x08;
pub const USAGE_LED_MUTE: u16 = 0x09;

pub const UDEV_HID_RULE_CONTENT: &str = r#"# Rock'n'Roll USB headset / speakerphone HID telephony mute & LED sync
SUBSYSTEM=="hidraw", ATTRS{bInterfaceClass}=="03", TAG+="uaccess"
"#;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HidTelephonyDevice {
    pub hidraw_path: PathBuf,
    pub device_name: String,
    pub writable: bool,
    pub supports_phone_mute: bool,
    pub supports_mute_led: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HidMuteEvent {
    ToggleMute,
    SetMuted(bool),
}

/// Inspects a raw USB HID report descriptor to detect HID Usage Page `0x0B` (Telephony)
/// `Phone Mute` (`0x2F`) / `Hook Switch` (`0x20`) and LED Usage Page `0x08` `Mute` (`0x09`).
pub fn inspect_telephony_descriptor(desc: &[u8]) -> (bool, bool) {
    let mut i = 0usize;
    let mut current_page: u16 = 0;
    let mut has_telephony_mute = false;
    let mut has_mute_led = false;

    while i < desc.len() {
        let prefix = desc[i];
        if prefix == 0xFE {
            // Long item: [0xFE, data_size, tag, ...data]
            let size = desc.get(i + 1).copied().unwrap_or(0) as usize;
            i = i.saturating_add(3 + size);
            continue;
        }
        let size_code = prefix & 0x03;
        let payload_len = match size_code {
            0 => 0,
            1 => 1,
            2 => 2,
            3 => 4,
            _ => 0,
        };
        let item_type = (prefix >> 2) & 0x03;
        let tag = (prefix >> 4) & 0x0F;
        if i + 1 + payload_len > desc.len() {
            break;
        }
        let val = match payload_len {
            0 => 0u32,
            1 => desc[i + 1] as u32,
            2 => u16::from_le_bytes([desc[i + 1], desc[i + 2]]) as u32,
            4 => u32::from_le_bytes([desc[i + 1], desc[i + 2], desc[i + 3], desc[i + 4]]),
            _ => 0,
        };

        // Global Usage Page (type=1, tag=0)
        if item_type == 1 && tag == 0 {
            current_page = val as u16;
        }
        // Local Usage (type=2, tag=0)
        if item_type == 2 && tag == 0 {
            let usage = val as u16;
            if current_page == TELEPHONY_USAGE_PAGE
                && (usage == USAGE_PHONE_MUTE || usage == USAGE_HOOK_SWITCH)
            {
                has_telephony_mute = true;
            }
            if current_page == TELEPHONY_LED_USAGE_PAGE && usage == USAGE_LED_MUTE {
                has_mute_led = true;
            }
        }
        i += 1 + payload_len;
    }

    (has_telephony_mute, has_mute_led)
}

#[cfg(target_os = "linux")]
pub fn scan_hid_telephony_devices() -> Vec<HidTelephonyDevice> {
    let mut out = Vec::new();
    let Ok(entries) = std::fs::read_dir("/sys/class/hidraw") else {
        return out;
    };
    let mut names: Vec<String> = entries
        .filter_map(|e| e.ok())
        .filter_map(|e| e.file_name().into_string().ok())
        .collect();
    names.sort();

    for name in names {
        let sys_dir = PathBuf::from("/sys/class/hidraw").join(&name);
        let Ok(desc) = std::fs::read(sys_dir.join("device/report_descriptor")) else {
            continue;
        };
        let (supports_phone_mute, supports_mute_led) = inspect_telephony_descriptor(&desc);
        if !supports_phone_mute && !supports_mute_led {
            continue;
        }
        let dev_path = PathBuf::from("/dev").join(&name);
        let writable = std::fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(&dev_path)
            .is_ok();
        let uevent = std::fs::read_to_string(sys_dir.join("device/uevent")).unwrap_or_default();
        let device_name = uevent
            .lines()
            .find_map(|l| l.strip_prefix("HID_NAME="))
            .unwrap_or(&name)
            .to_string();
        out.push(HidTelephonyDevice {
            hidraw_path: dev_path,
            device_name,
            writable,
            supports_phone_mute,
            supports_mute_led,
        });
    }
    out
}

#[cfg(not(target_os = "linux"))]
pub fn scan_hid_telephony_devices() -> Vec<HidTelephonyDevice> {
    Vec::new()
}

/// Builds the non-blocking 1-click `pkexec` command to install `70-rocknroll-hid.rules`
/// when running from a raw `.AppImage` without preinstalled `.deb`/`.rpm` udev rules.
pub fn pkexec_install_udev_rule_args() -> Vec<String> {
    vec![
        "sh".into(),
        "-c".into(),
        format!(
            "printf '%s' '{}' > /etc/udev/rules.d/70-rocknroll-hid.rules && udevadm control --reload-rules && udevadm trigger --subsystem-match=hidraw",
            UDEV_HID_RULE_CONTENT.replace('\'', "'\\''")
        ),
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_telephony_mute_and_led_hid_descriptors() {
        // Usage Page (Telephony 0x0B), Usage (Phone Mute 0x2F), Usage Page (LED 0x08), Usage (Mute 0x09)
        let desc = [0x05, 0x0B, 0x09, 0x2F, 0x05, 0x08, 0x09, 0x09];
        assert_eq!(inspect_telephony_descriptor(&desc), (true, true));

        // Keyboard descriptor (Generic Desktop 0x01, Keyboard 0x06) must be ignored.
        let kbd = [0x05, 0x01, 0x09, 0x06];
        assert_eq!(inspect_telephony_descriptor(&kbd), (false, false));
    }
}
