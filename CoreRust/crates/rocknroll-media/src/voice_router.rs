use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use thiserror::Error;
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum VoiceBackend {
    DirectMl,
    Cuda,
    Cpu,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum VoiceReadiness {
    Unavailable,
    Preparing,
    Ready,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum VoiceBackendState {
    Unavailable,
    Preparing,
    Ready,
    Synthesizing,
}

#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum VoiceRouterError {
    #[error("Voice synthesis backend is unavailable.")]
    Unavailable,
    #[error("Voice synthesis backend is busy.")]
    Busy,
    #[error("Voice synthesis request expired or was cancelled.")]
    Expired,
    #[error("Voice synthesis backend was invalidated.")]
    Invalidated,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RouterSnapshot {
    pub readiness: VoiceReadiness,
    pub state: VoiceBackendState,
    pub active_backend: Option<VoiceBackend>,
}

/// Binary length-prefixed wire protocol between `CoreRust` and `rock-voice-worker.exe`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum ClonedVoiceWireMessage {
    Ping,
    Ready {
        backend: VoiceBackend,
        sample_rate_hz: u32,
    },
    Synthesize {
        request_id: Uuid,
        text: String,
        voice_cache_id: String,
    },
    AudioChunk {
        request_id: Uuid,
        samples_f32: Vec<f32>,
    },
    Done {
        request_id: Uuid,
    },
    Cancel {
        request_id: Uuid,
    },
    Error {
        request_id: Option<Uuid>,
        message: String,
    },
    Shutdown,
}

impl ClonedVoiceWireMessage {
    pub fn encode_frame(&self) -> Result<Vec<u8>, serde_json::Error> {
        let json = serde_json::to_vec(self)?;
        let len = (json.len() as u32).to_be_bytes();
        let mut out = Vec::with_capacity(4 + json.len());
        out.extend_from_slice(&len);
        out.extend_from_slice(&json);
        Ok(out)
    }

    pub fn decode_payload(payload: &[u8]) -> Result<Self, serde_json::Error> {
        serde_json::from_slice(payload)
    }
}

/// Mirrors `NativeMacGuest/Attention/ClonedVoiceBackendRouter.swift` readiness/cancellation/generation rules.
#[derive(Debug, Default)]
pub struct ClonedVoiceBackendRouter {
    readiness: HashMap<VoiceBackend, VoiceReadiness>,
    active_backend: Option<VoiceBackend>,
    active_request: Option<Uuid>,
    cancelled_requests: HashSet<Uuid>,
    generation: u64,
}

impl ClonedVoiceBackendRouter {
    pub fn set_readiness(&mut self, backend: VoiceBackend, readiness: VoiceReadiness) {
        self.readiness.insert(backend, readiness);
    }

    pub fn preferred_ready_backend(&self) -> Option<VoiceBackend> {
        for candidate in [VoiceBackend::DirectMl, VoiceBackend::Cuda, VoiceBackend::Cpu] {
            if self.readiness.get(&candidate) == Some(&VoiceReadiness::Ready) {
                return Some(candidate);
            }
        }
        None
    }

    pub fn begin_request(&mut self) -> Result<(Uuid, VoiceBackend, u64), VoiceRouterError> {
        if self.active_request.is_some() {
            return Err(VoiceRouterError::Busy);
        }
        let backend = self
            .preferred_ready_backend()
            .ok_or(VoiceRouterError::Unavailable)?;
        let id = Uuid::new_v4();
        self.generation += 1;
        self.active_backend = Some(backend);
        self.active_request = Some(id);
        Ok((id, backend, self.generation))
    }

    pub fn cancel_request(&mut self, id: Uuid) {
        self.cancelled_requests.insert(id);
        if self.active_request == Some(id) {
            self.active_request = None;
            self.active_backend = None;
            self.generation += 1;
        }
    }

    pub fn complete_request(&mut self, id: Uuid, generation: u64) -> Result<(), VoiceRouterError> {
        if self.cancelled_requests.remove(&id) || generation != self.generation {
            return Err(VoiceRouterError::Expired);
        }
        if self.active_request != Some(id) {
            return Err(VoiceRouterError::Invalidated);
        }
        self.active_request = None;
        self.active_backend = None;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn enforces_readiness_priority_and_cancellation() {
        let mut router = ClonedVoiceBackendRouter::default();
        assert_eq!(router.begin_request().unwrap_err(), VoiceRouterError::Unavailable);

        router.set_readiness(VoiceBackend::Cpu, VoiceReadiness::Ready);
        router.set_readiness(VoiceBackend::DirectMl, VoiceReadiness::Ready);

        let (id, backend, gen) = router.begin_request().unwrap();
        assert_eq!(backend, VoiceBackend::DirectMl);
        assert_eq!(router.begin_request().unwrap_err(), VoiceRouterError::Busy);

        router.cancel_request(id);
        assert_eq!(
            router.complete_request(id, gen).unwrap_err(),
            VoiceRouterError::Expired
        );
    }
}
