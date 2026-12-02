use crate::engine::SessionError;
use rocknroll_domain::JoinDestination;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderCapabilities {
    pub can_read_chat: bool,
    pub can_send_chat: bool,
    pub supports_reactions: bool,
    pub supports_live_transcript: bool,
    pub screen_share_replaces_camera: bool,
}

pub trait ProviderAdapter {
    fn capabilities(&self) -> ProviderCapabilities;
    fn connect(&mut self, destination: &JoinDestination) -> Result<(), SessionError>;
    fn disconnect(&mut self);
}

pub struct RockAdapter;
impl ProviderAdapter for RockAdapter {
    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities {
            can_read_chat: true,
            can_send_chat: true,
            supports_reactions: true,
            supports_live_transcript: false,
            screen_share_replaces_camera: false,
        }
    }
    fn connect(&mut self, _destination: &JoinDestination) -> Result<(), SessionError> {
        Ok(())
    }
    fn disconnect(&mut self) {}
}

pub struct GuestAdapter;
impl ProviderAdapter for GuestAdapter {
    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities {
            can_read_chat: true,
            can_send_chat: true,
            supports_reactions: true,
            supports_live_transcript: true,
            screen_share_replaces_camera: false,
        }
    }
    fn connect(&mut self, _destination: &JoinDestination) -> Result<(), SessionError> {
        Ok(())
    }
    fn disconnect(&mut self) {}
}

pub struct TelemostAdapter;
impl ProviderAdapter for TelemostAdapter {
    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities {
            can_read_chat: true,
            can_send_chat: false,
            supports_reactions: false,
            supports_live_transcript: false,
            screen_share_replaces_camera: false,
        }
    }
    fn connect(&mut self, _destination: &JoinDestination) -> Result<(), SessionError> {
        Ok(())
    }
    fn disconnect(&mut self) {}
}

pub struct TrueConfAdapter;
impl ProviderAdapter for TrueConfAdapter {
    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities {
            can_read_chat: false,
            can_send_chat: false,
            supports_reactions: false,
            supports_live_transcript: false,
            screen_share_replaces_camera: true,
        }
    }
    fn connect(&mut self, _destination: &JoinDestination) -> Result<(), SessionError> {
        Ok(())
    }
    fn disconnect(&mut self) {}
}

pub struct JitsiAdapter;
impl ProviderAdapter for JitsiAdapter {
    fn capabilities(&self) -> ProviderCapabilities {
        ProviderCapabilities {
            can_read_chat: true,
            can_send_chat: true,
            supports_reactions: true,
            supports_live_transcript: false,
            screen_share_replaces_camera: false,
        }
    }
    fn connect(&mut self, _destination: &JoinDestination) -> Result<(), SessionError> {
        Ok(())
    }
    fn disconnect(&mut self) {}
}
