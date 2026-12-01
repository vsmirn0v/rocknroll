// Ensure Cargo links `livekit` -> `webrtc-sys` -> static `webrtc.lib` into standalone
// `rocknroll-media` unit-test binaries.
use livekit as _;

extern "C" {
    fn lk_rtc_set_application_capture_muted(muted: bool);
    fn lk_rtc_application_capture_state() -> u64;
    fn lk_rtc_unmute_application_capture_if_state(expected_state: u64) -> bool;
}

/// Sets the lock-free WebRTC M157 ADM application capture mute state.
/// Passing `true` advances the monotonic generation tag so stale unmute attempts fail closed.
pub fn set_native_capture_muted(muted: bool) {
    unsafe { lk_rtc_set_application_capture_muted(muted) }
}

/// Reads the current lock-free generation-tagged capture gate word (bit 0 = muted).
pub fn native_capture_state() -> u64 {
    unsafe { lk_rtc_application_capture_state() }
}

/// Returns true when the native WebRTC M157 ADM gate is currently muted.
pub fn is_native_capture_muted() -> bool {
    (native_capture_state() & 1) != 0
}

/// Atomically unmutes the native gate only if its state still equals `expected_state`.
pub fn unmute_native_capture_if_state(expected_state: u64) -> bool {
    unsafe { lk_rtc_unmute_application_capture_if_state(expected_state) }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    static GATE_TEST_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn native_webrtc_m157_audio_gate_exports_link_and_roundtrip() {
        let _guard = GATE_TEST_LOCK.lock().unwrap();

        set_native_capture_muted(true);
        assert!(is_native_capture_muted());

        let token = native_capture_state();
        assert_ne!(token & 1, 0);

        // Intervening mute bumps the generation counter, invalidating `token`.
        set_native_capture_muted(true);
        assert!(!unmute_native_capture_if_state(token));
        assert!(is_native_capture_muted());

        let token2 = native_capture_state();
        assert_ne!(token2, token);
        assert!(unmute_native_capture_if_state(token2));
        assert!(!is_native_capture_muted());

        set_native_capture_muted(true);
        assert!(is_native_capture_muted());
    }
}
