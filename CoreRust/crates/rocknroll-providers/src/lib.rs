pub mod adapters;
pub mod calendar_discovery;
pub mod engine;
pub mod events;
pub mod guest_bootstrap;
pub mod jam_service;
pub mod jitsi_bootstrap;
pub mod jitsi_session;
#[cfg(feature = "livekit-webrtc")]
pub mod livekit_rock;
pub mod tls;

pub use adapters::{
    GuestAdapter, JitsiAdapter, ProviderAdapter, ProviderCapabilities, RockAdapter, TelemostAdapter,
    TrueConfAdapter,
};
pub use calendar_discovery::EngineDetector;
pub use engine::{
    MediaIntent, MeetingSession, ReconnectKind, SessionError, SessionPhase, UniversalMeetingEngine,
};
pub use events::{ChatMessageEvent, LiveParticipantInfo, ReactionEvent};
pub use guest_bootstrap::{GuestBootstrapError, GuestBootstrapService, GuestPreparedRoom};
pub use jam_service::{JamCredentials, JamDetails, JamService, JamServiceError};
pub use jitsi_bootstrap::{JitsiBootstrapError, JitsiBootstrapService, JitsiPreparedRoom};
pub use jitsi_session::JitsiLiveSession;
#[cfg(feature = "livekit-webrtc")]
pub use livekit_rock::{LatestVideoFrame, LiveKitRockSession, LiveRoomSnapshot};
