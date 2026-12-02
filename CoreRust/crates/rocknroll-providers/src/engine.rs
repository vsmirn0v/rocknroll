use crate::adapters::{
    GuestAdapter, JitsiAdapter, ProviderAdapter, ProviderCapabilities, RockAdapter, TelemostAdapter,
    TrueConfAdapter,
};
use rocknroll_domain::{JoinDestination, MeetingEngineKind};
use rocknroll_media::ApplicationCaptureGate;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use thiserror::Error;
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum SessionPhase {
    Idle,
    Connecting,
    Connected,
    Recovering,
    Leaving,
    Disconnected,
    TeardownFailed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ReconnectKind {
    AutomaticRecovery,
    ExplicitUserReconnect,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct MediaIntent {
    pub microphone_enabled: bool,
    pub camera_enabled: bool,
    pub screen_share_enabled: bool,
}

#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum SessionError {
    #[error("Rejoin blocked until previous teardown uncertainty is cleared.")]
    TeardownBlocked,
    #[error("Provider does not support this capability: {0}")]
    UnsupportedCapability(&'static str),
    #[error("Session is not connected.")]
    NotConnected,
}

pub struct MeetingSession {
    pub id: Uuid,
    pub destination: JoinDestination,
    pub phase: SessionPhase,
    pub intent: MediaIntent,
    pub adapter: Box<dyn ProviderAdapter + Send + Sync>,
    pub capture_gate: Arc<ApplicationCaptureGate>,
}

impl MeetingSession {
    pub fn connect_fresh(&mut self) -> Result<(), SessionError> {
        if self.phase == SessionPhase::TeardownFailed {
            return Err(SessionError::TeardownBlocked);
        }
        // Fresh joins always start muted with camera and share off.
        self.intent = MediaIntent::default();
        self.capture_gate.set_muted(true);
        self.phase = SessionPhase::Connecting;
        self.adapter.connect(&self.destination)?;
        self.phase = SessionPhase::Connected;
        Ok(())
    }

    pub fn reconnect(&mut self, kind: ReconnectKind) -> Result<(), SessionError> {
        if self.phase == SessionPhase::TeardownFailed {
            return Err(SessionError::TeardownBlocked);
        }
        match kind {
            ReconnectKind::ExplicitUserReconnect => {
                self.intent = MediaIntent::default();
                self.capture_gate.set_muted(true);
                self.phase = SessionPhase::Connecting;
            }
            ReconnectKind::AutomaticRecovery => {
                // Automatic network recovery preserves accepted media intent.
                self.capture_gate.set_muted(!self.intent.microphone_enabled);
                self.phase = SessionPhase::Recovering;
            }
        }
        self.adapter.connect(&self.destination)?;
        self.phase = SessionPhase::Connected;
        Ok(())
    }

    pub fn set_microphone(&mut self, enabled: bool) -> Result<(), SessionError> {
        if self.phase != SessionPhase::Connected {
            return Err(SessionError::NotConnected);
        }
        self.intent.microphone_enabled = enabled;
        self.capture_gate.set_muted(!enabled);
        Ok(())
    }

    pub fn set_camera(&mut self, enabled: bool) -> Result<(), SessionError> {
        if self.phase != SessionPhase::Connected {
            return Err(SessionError::NotConnected);
        }
        self.intent.camera_enabled = enabled;
        Ok(())
    }

    pub fn set_screen_share(&mut self, enabled: bool) -> Result<(), SessionError> {
        if self.phase != SessionPhase::Connected {
            return Err(SessionError::NotConnected);
        }
        self.intent.screen_share_enabled = enabled;
        if enabled && self.capabilities().screen_share_replaces_camera {
            self.intent.camera_enabled = false;
        }
        Ok(())
    }

    pub fn send_chat(&self, text: &str) -> Result<(), SessionError> {
        if self.phase != SessionPhase::Connected {
            return Err(SessionError::NotConnected);
        }
        if !self.capabilities().can_send_chat {
            return Err(SessionError::UnsupportedCapability("anonymous chat send"));
        }
        let _ = text;
        Ok(())
    }

    pub fn leave(&mut self, teardown_ok: bool) {
        self.phase = SessionPhase::Leaving;
        self.intent = MediaIntent::default();
        self.capture_gate.set_muted(true);
        self.adapter.disconnect();
        self.phase = if teardown_ok {
            SessionPhase::Disconnected
        } else {
            SessionPhase::TeardownFailed
        };
    }

    pub fn capabilities(&self) -> ProviderCapabilities {
        self.adapter.capabilities()
    }
}

pub struct UniversalMeetingEngine {
    sessions: HashMap<Uuid, MeetingSession>,
    departing_sessions: HashSet<Uuid>,
    pending_join_after_leave: Option<JoinDestination>,
}

impl Default for UniversalMeetingEngine {
    fn default() -> Self {
        Self::new()
    }
}

impl UniversalMeetingEngine {
    pub fn new() -> Self {
        Self {
            sessions: HashMap::new(),
            departing_sessions: HashSet::new(),
            pending_join_after_leave: None,
        }
    }

    pub fn visible_session_ids(&self) -> Vec<Uuid> {
        self.sessions
            .keys()
            .copied()
            .filter(|id| !self.departing_sessions.contains(id))
            .collect()
    }

    pub fn create_session(&mut self, destination: JoinDestination) -> Result<Uuid, SessionError> {
        if self
            .sessions
            .values()
            .any(|s| s.phase == SessionPhase::TeardownFailed)
        {
            return Err(SessionError::TeardownBlocked);
        }
        let id = Uuid::new_v4();
        let adapter: Box<dyn ProviderAdapter + Send + Sync> = match destination.engine_kind() {
            MeetingEngineKind::Community => Box::new(RockAdapter),
            MeetingEngineKind::Guest => Box::new(GuestAdapter),
            MeetingEngineKind::Telemost => Box::new(TelemostAdapter),
            MeetingEngineKind::Trueconf => Box::new(TrueConfAdapter),
            MeetingEngineKind::Jitsi => Box::new(JitsiAdapter),
        };
        let session = MeetingSession {
            id,
            destination,
            phase: SessionPhase::Idle,
            intent: MediaIntent::default(),
            adapter,
            capture_gate: Arc::new(ApplicationCaptureGate::new(true)),
        };
        self.sessions.insert(id, session);
        Ok(id)
    }

    /// Queues a follow-up join if an instant leave is still draining in the background,
    /// otherwise creates the session immediately (`763b3ad4` parity).
    pub fn queue_or_create_session(
        &mut self,
        destination: JoinDestination,
    ) -> Result<Option<Uuid>, SessionError> {
        if !self.departing_sessions.is_empty() {
            self.pending_join_after_leave = Some(destination);
            return Ok(None);
        }
        self.create_session(destination).map(Some)
    }

    /// Hides the departing session immediately and mutes capture synchronously so the UI
    /// updates in <1ms while network/WebRTC teardown drains asynchronously.
    pub fn start_instant_leave(&mut self, id: &Uuid) -> bool {
        let Some(sess) = self.sessions.get_mut(id) else {
            return false;
        };
        sess.intent = MediaIntent::default();
        sess.capture_gate.set_muted(true);
        sess.phase = SessionPhase::Leaving;
        self.departing_sessions.insert(*id);
        true
    }

    /// Completes asynchronous leave teardown and returns any queued follow-up join once
    /// all departing sessions finish draining.
    pub fn finish_leave_drain(&mut self, id: &Uuid, teardown_ok: bool) -> Option<JoinDestination> {
        if let Some(sess) = self.sessions.get_mut(id) {
            sess.leave(teardown_ok);
        }
        self.departing_sessions.remove(id);
        if teardown_ok {
            self.sessions.remove(id);
        }
        if self.departing_sessions.is_empty() {
            self.pending_join_after_leave.take()
        } else {
            None
        }
    }

    pub fn session_mut(&mut self, id: &Uuid) -> Option<&mut MeetingSession> {
        self.sessions.get_mut(id)
    }

    pub fn clear_session(&mut self, id: &Uuid) {
        self.departing_sessions.remove(id);
        self.sessions.remove(id);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn enforces_muted_start_reconnect_intent_and_provider_limits() {
        let mut engine = UniversalMeetingEngine::new();

        let rock = JoinDestination::parse("https://rock.glowsoft.ru/jams/test", None).unwrap();
        let sid = engine.create_session(rock).unwrap();
        let s = engine.session_mut(&sid).unwrap();
        s.connect_fresh().unwrap();
        assert!(s.capture_gate.is_muted());
        assert!(!s.intent.microphone_enabled);

        s.set_microphone(true).unwrap();
        assert!(!s.capture_gate.is_muted());

        // Automatic recovery preserves mic intent; explicit reconnect resets to muted.
        s.reconnect(ReconnectKind::AutomaticRecovery).unwrap();
        assert!(s.intent.microphone_enabled);
        assert!(!s.capture_gate.is_muted());

        s.reconnect(ReconnectKind::ExplicitUserReconnect).unwrap();
        assert!(!s.intent.microphone_enabled);
        assert!(s.capture_gate.is_muted());

        // Telemost denies anonymous chat send; TrueConf replaces camera on screen share.
        let tm = JoinDestination::parse("https://telemost.yandex.ru/j/999", None).unwrap();
        let tm_id = engine.create_session(tm).unwrap();
        let tm_sess = engine.session_mut(&tm_id).unwrap();
        tm_sess.connect_fresh().unwrap();
        assert!(tm_sess.send_chat("hi").is_err());

        let tc = JoinDestination::verified(
            &"https://vc.example.com/c/room1".parse().unwrap(),
            MeetingEngineKind::Trueconf,
        )
        .unwrap();
        let tc_id = engine.create_session(tc).unwrap();
        let tc_sess = engine.session_mut(&tc_id).unwrap();
        tc_sess.connect_fresh().unwrap();
        tc_sess.set_camera(true).unwrap();
        tc_sess.set_screen_share(true).unwrap();
        assert!(!tc_sess.intent.camera_enabled);

        let jitsi = JoinDestination::verified(
            &"https://jitsi.example.com/DK5".parse().unwrap(),
            MeetingEngineKind::Jitsi,
        )
        .unwrap();
        let jitsi_id = engine.create_session(jitsi).unwrap();
        let jitsi_sess = engine.session_mut(&jitsi_id).unwrap();
        jitsi_sess.connect_fresh().unwrap();
        assert!(jitsi_sess.capabilities().can_send_chat);
        assert!(jitsi_sess.capabilities().supports_reactions);
        assert!(!jitsi_sess.capabilities().screen_share_replaces_camera);
        jitsi_sess.send_chat("hello jitsi").unwrap();
    }

    #[test]
    fn instant_leave_hides_session_immediately_and_queues_follow_up_join() {
        let mut engine = UniversalMeetingEngine::new();
        let rock = JoinDestination::parse("https://rock.glowsoft.ru/jams/test", None).unwrap();
        let sid = engine.create_session(rock.clone()).unwrap();
        engine.session_mut(&sid).unwrap().connect_fresh().unwrap();
        engine.session_mut(&sid).unwrap().set_microphone(true).unwrap();

        assert!(engine.start_instant_leave(&sid));
        assert!(engine.visible_session_ids().is_empty());
        assert!(engine.session_mut(&sid).unwrap().capture_gate.is_muted());

        // Follow-up join while draining queues rather than starting overlapping teardown.
        let tm = JoinDestination::parse("https://telemost.yandex.ru/j/777", None).unwrap();
        assert_eq!(engine.queue_or_create_session(tm.clone()).unwrap(), None);

        let queued = engine.finish_leave_drain(&sid, true);
        assert_eq!(queued, Some(tm));
        assert!(engine.session_mut(&sid).is_none());
    }
}
