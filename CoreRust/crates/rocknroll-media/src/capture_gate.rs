use std::sync::atomic::{AtomicU64, Ordering};

/// Lock-free generation-tagged capture gate matching `Experiments/WebRTCM157/desktop-audio-gate.patch`.
/// Bit 0 = muted (1) / unmuted (0). Bits 1..63 = monotonic generation counter.
/// Starts muted (`1`) so fresh joins never leak microphone PCM before explicit user unmute.
pub struct ApplicationCaptureGate {
    state: AtomicU64,
    #[cfg_attr(not(feature = "livekit-webrtc"), allow(dead_code))]
    native_linked: bool,
}

impl Default for ApplicationCaptureGate {
    fn default() -> Self {
        Self::new(true)
    }
}

impl ApplicationCaptureGate {
    pub fn new(initially_muted: bool) -> Self {
        let initial = if initially_muted { 1 } else { 0 };
        Self {
            state: AtomicU64::new(initial),
            native_linked: false,
        }
    }

    /// Creates a capture gate synchronized with the process-wide native WebRTC M157
    /// `lk_rtc_*` audio-device gate when `livekit-webrtc` is compiled in.
    pub fn new_native_linked(initially_muted: bool) -> Self {
        #[cfg(feature = "livekit-webrtc")]
        {
            crate::native_webrtc_gate::set_native_capture_muted(initially_muted);
            let native_state = crate::native_webrtc_gate::native_capture_state();
            Self {
                state: AtomicU64::new(native_state),
                native_linked: true,
            }
        }
        #[cfg(not(feature = "livekit-webrtc"))]
        {
            Self::new(initially_muted)
        }
    }

    pub fn state(&self) -> u64 {
        #[cfg(feature = "livekit-webrtc")]
        if self.native_linked {
            return crate::native_webrtc_gate::native_capture_state();
        }
        self.state.load(Ordering::Acquire)
    }

    pub fn is_muted(&self) -> bool {
        (self.state() & 1) != 0
    }

    /// Muting always increments the generation so any in-flight permission or
    /// headset unmute attempt holding an older `expected_state` is rejected.
    pub fn set_muted(&self, muted: bool) {
        #[cfg(feature = "livekit-webrtc")]
        if self.native_linked {
            crate::native_webrtc_gate::set_native_capture_muted(muted);
            self.state
                .store(crate::native_webrtc_gate::native_capture_state(), Ordering::Release);
            return;
        }
        let mut prev = self.state.load(Ordering::Acquire);
        while muted || (prev & 1) != u64::from(muted) {
            let next = ((prev & !1u64) + 2) | u64::from(muted);
            match self.state.compare_exchange_weak(
                prev,
                next,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => return,
                Err(actual) => prev = actual,
            }
        }
    }

    pub fn unmute_if_state(&self, expected_state: u64) -> bool {
        #[cfg(feature = "livekit-webrtc")]
        if self.native_linked {
            let ok = crate::native_webrtc_gate::unmute_native_capture_if_state(expected_state);
            self.state
                .store(crate::native_webrtc_gate::native_capture_state(), Ordering::Release);
            return ok;
        }
        let next = if (expected_state & 1) != 0 {
            (expected_state & !1u64) + 2
        } else {
            expected_state
        };
        self.state
            .compare_exchange(expected_state, next, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
    }

    /// Zeroes outgoing 16-bit PCM frames synchronously when muted.
    pub fn gate_pcm16_in_place(&self, samples: &mut [i16]) -> bool {
        if self.is_muted() {
            samples.fill(0);
            true
        } else {
            false
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::thread;

    #[test]
    fn rejects_stale_unmute_after_intervening_mute() {
        let gate = ApplicationCaptureGate::new(true);
        let token = gate.state();
        gate.set_muted(true); // user or OS mute invalidates pending unmute
        assert!(!gate.unmute_if_state(token));
        assert!(gate.is_muted());

        let token2 = gate.state();
        assert!(gate.unmute_if_state(token2));
        assert!(!gate.is_muted());
    }

    #[test]
    fn zeroes_pcm_when_muted_and_survives_concurrency() {
        let gate = Arc::new(ApplicationCaptureGate::new(true));
        let mut buf = vec![1234i16; 480];
        assert!(gate.gate_pcm16_in_place(&mut buf));
        assert!(buf.iter().all(|&s| s == 0));

        let handles: Vec<_> = (0..4)
            .map(|i| {
                let g = Arc::clone(&gate);
                thread::spawn(move || {
                    for n in 0..500 {
                        let s = g.state();
                        if (i + n) % 3 == 0 {
                            g.set_muted(true);
                        } else {
                            let _ = g.unmute_if_state(s);
                        }
                    }
                })
            })
            .collect();
        for h in handles {
            h.join().unwrap();
        }
        gate.set_muted(true);
        assert!(gate.is_muted());
    }
}
