use crate::targets::{JoinDestination, MeetingEngineKind};
use serde::{Deserialize, Serialize};
use std::collections::{HashSet, VecDeque};
use thiserror::Error;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MeetingInputPolicy {
    pub maximum_name_scalars: usize,
}

impl MeetingInputPolicy {
    pub fn for_engine(engine: MeetingEngineKind) -> Self {
        Self {
            maximum_name_scalars: if engine == MeetingEngineKind::Community {
                60
            } else {
                80
            },
        }
    }

    pub fn for_destination(dest: &JoinDestination) -> Self {
        Self::for_engine(dest.engine_kind())
    }

    pub fn accepts(&self, name: &str) -> bool {
        let clean = name.trim();
        !clean.is_empty()
            && clean.chars().count() <= self.maximum_name_scalars
            && !clean.chars().any(|c| c.is_control())
    }
}

#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum RoomChatError {
    #[error("This message is too long to send. Shorten it and try again.")]
    TooLarge,
    #[error("Invalid chat packet payload.")]
    InvalidPayload,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RoomChatPacket {
    pub id: String,
    pub text: String,
}

impl RoomChatPacket {
    pub const TOPIC: &'static str = "rock.chat.v1";
    pub const MAXIMUM_SCALARS: usize = 2_000;
    pub const MAXIMUM_BYTES: usize = 16_384;

    pub fn new(id: impl Into<String>, text: impl Into<String>) -> Self {
        Self {
            id: id.into(),
            text: text.into(),
        }
    }

    pub fn encode(&self) -> Result<Vec<u8>, RoomChatError> {
        if self.id.is_empty()
            || self.id.len() > 64
            || self.text.is_empty()
            || self.text.chars().count() > Self::MAXIMUM_SCALARS
        {
            return Err(RoomChatError::TooLarge);
        }
        let data = serde_json::to_vec(self).map_err(|_| RoomChatError::InvalidPayload)?;
        if data.len() > Self::MAXIMUM_BYTES {
            return Err(RoomChatError::TooLarge);
        }
        Ok(data)
    }

    pub fn decode(data: &[u8]) -> Result<Self, RoomChatError> {
        if data.len() > Self::MAXIMUM_BYTES {
            return Err(RoomChatError::TooLarge);
        }
        let packet: Self =
            serde_json::from_slice(data).map_err(|_| RoomChatError::InvalidPayload)?;
        let _ = packet.encode()?;
        Ok(packet)
    }

    pub fn accepts(text: &str) -> bool {
        Self::new("0".repeat(36), text).encode().is_ok()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MeetingReaction {
    Heart,
    Like,
    Smile,
    Applause,
    Fire,
    Wave,
    Handshake,
    Thanks,
    Thinking,
    Sad,
    Dislike,
    Surprise,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReactionSource {
    Manual,
    Camera,
}

#[derive(Debug, Default)]
pub struct ReactionSendGate {
    last_send: Option<f64>,
    seen: HashSet<String>,
    order: VecDeque<String>,
}

impl ReactionSendGate {
    pub fn accept(&mut self, source: ReactionSource, now: f64, effect_id: Option<&str>) -> bool {
        if !now.is_finite() {
            return false;
        }
        if source == ReactionSource::Camera {
            let Some(id) = effect_id.filter(|s| !s.is_empty()) else {
                return false;
            };
            if !self.seen.insert(id.to_string()) {
                return false;
            }
            self.order.push_back(id.to_string());
            if self.order.len() > 64 {
                if let Some(evicted) = self.order.pop_front() {
                    self.seen.remove(&evicted);
                }
            }
        }
        let interval = match source {
            ReactionSource::Manual => 0.35,
            ReactionSource::Camera => 3.0,
        };
        if let Some(prev) = self.last_send {
            if now - prev < interval {
                return false;
            }
        }
        self.last_send = Some(now);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn enforces_input_policy_and_chat_limits() {
        let community = MeetingInputPolicy::for_engine(MeetingEngineKind::Community);
        assert!(community.accepts("Victor"));
        assert!(!community.accepts("   "));
        assert!(!community.accepts("Bad\nName"));
        assert!(!community.accepts(&"a".repeat(61)));

        let max_msg = "x".repeat(RoomChatPacket::MAXIMUM_SCALARS);
        assert!(RoomChatPacket::accepts(&max_msg));
        let pkt = RoomChatPacket::new("msg-1", "Hello Windows");
        let encoded = pkt.encode().unwrap();
        assert_eq!(RoomChatPacket::decode(&encoded).unwrap(), pkt);
        assert!(!RoomChatPacket::accepts(&"x".repeat(2001)));
    }

    #[test]
    fn reaction_gate_throttles_and_deduplicates() {
        let mut gate = ReactionSendGate::default();
        assert!(gate.accept(ReactionSource::Manual, 1.0, None));
        assert!(!gate.accept(ReactionSource::Manual, 1.2, None));
        assert!(gate.accept(ReactionSource::Manual, 1.4, None));

        assert!(gate.accept(ReactionSource::Camera, 5.0, Some("fx-1")));
        assert!(!gate.accept(ReactionSource::Camera, 10.0, Some("fx-1")));
        assert!(gate.accept(ReactionSource::Camera, 8.5, Some("fx-2")));
    }
}
