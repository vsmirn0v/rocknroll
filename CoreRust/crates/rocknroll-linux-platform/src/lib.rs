pub mod audio;
pub mod camera;
pub mod cdp_board;
pub mod dlopen;
pub mod ed25519;
pub mod hid;
pub mod mtls;
pub mod portal;
pub mod secrets;

pub use audio::{
    build_echo_free_capture_plan, is_bluetooth_hfp_profile, probe_audio_runtime,
    recover_audio_route, AudioBackendKind, AudioDirection, AudioProcessingPolicy, AudioSnapshot,
    EchoFreeCapturePlan, GuestAudioProfile, LinuxAudioDevice,
};
pub use camera::{enumerate_v4l2_cameras, nv12_to_i420, yuyv_to_i420, CameraBackend, I420VideoFrame, V4l2CameraDevice};
pub use cdp_board::{
    build_cdp_launch_plan, downloaded_headless_browser_path, encode_cdp_pipe_frame,
    find_installed_chromium, verify_headless_browser_pack, CdpBoardError, ChromiumLaunchPlan,
};
pub use ed25519::{
    verify_ed25519_hex, verify_pinned_ed25519_hex, verify_sha256_and_signature,
    PINNED_LINUX_ED25519_PUBKEY_HEX, SignatureVerifyError,
};
pub use hid::{
    inspect_telephony_descriptor, pkexec_install_udev_rule_args, scan_hid_telephony_devices,
    HidMuteEvent, HidTelephonyDevice, UDEV_HID_RULE_CONTENT,
};
pub use mtls::{load_pkcs12_bytes, probe_pkcs11_module, ClientIdentityConfig, MtlsError};
pub use portal::{
    check_screencast_portal_available, compute_compositor_capabilities, detect_desktop_environment,
    inhibit_idle, is_on_battery, open_external_url, probe_status_notifier_watcher,
    send_desktop_notification, CompositorCapabilities, DesktopEnvironmentKind,
    PipPlacementStrategy, ScreenCastSessionSpec, WindowCloseAction,
};
pub use secrets::{
    default_vault_path, is_secret_service_available, secret_service_set, LocalEncryptedSecretVault,
    SecretStoreError,
};
