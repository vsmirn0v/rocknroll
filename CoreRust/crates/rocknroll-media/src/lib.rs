pub mod capture_gate;
#[cfg(feature = "livekit-webrtc")]
pub mod native_webrtc_gate;
pub mod screen_budget;
pub mod synthetic_audio;
pub mod voice_router;

pub use capture_gate::ApplicationCaptureGate;
pub use screen_budget::ScreenDetailBudget;
pub use synthetic_audio::SyntheticAudioFeeder;
pub use voice_router::{
    ClonedVoiceBackendRouter, ClonedVoiceWireMessage, VoiceBackend, VoiceBackendState,
    VoiceReadiness, VoiceRouterError,
};

/// Returns true when compiled with the `livekit-webrtc` M157 native media engine enabled.
pub fn is_livekit_webrtc_enabled() -> bool {
    cfg!(feature = "livekit-webrtc")
}
