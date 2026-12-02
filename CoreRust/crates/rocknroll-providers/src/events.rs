#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LiveParticipantInfo {
    pub id: String,
    pub name: String,
    pub speaking: bool,
    pub has_video: bool,
    pub is_sharing: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChatMessageEvent {
    pub id: String,
    pub sender_id: String,
    pub sender_name: String,
    pub text: String,
    pub timestamp_ms: i64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReactionEvent {
    pub sender_id: String,
    pub sender_name: String,
    pub reaction: String,
    pub timestamp_ms: i64,
}
