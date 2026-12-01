use base64::{engine::general_purpose::STANDARD, Engine as _};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use thiserror::Error;
use url::Url;

pub const MAX_INVITATION_BYTES: usize = 4096;
pub const TELEMOST_HOSTS: [&str; 2] = ["telemost.yandex.ru", "telemost.360.yandex.ru"];

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MeetingEngineKind {
    Guest,
    Community,
    Telemost,
    Trueconf,
}

impl MeetingEngineKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Guest => "guest",
            Self::Community => "community",
            Self::Telemost => "telemost",
            Self::Trueconf => "trueconf",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "guest" => Some(Self::Guest),
            "community" => Some(Self::Community),
            "telemost" => Some(Self::Telemost),
            "trueconf" => Some(Self::Trueconf),
            _ => None,
        }
    }

    pub fn persistence_hint(&self) -> Option<Self> {
        match self {
            Self::Telemost | Self::Trueconf => None,
            other => Some(*other),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum MeetingEngineEvidence {
    Guest { endpoint: Url },
    Community,
    Telemost,
    Trueconf,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum MeetingEngineDetection {
    Verified(MeetingEngineEvidence),
    Ambiguous,
    Unknown,
}

#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum JoinError {
    #[error("Enter a complete HTTPS meeting invitation link.")]
    InvalidLink,
    #[error("Enter a valid Rock’n’Roll jam link.")]
    InvalidJamLink,
    #[error("Invalid HTTPS guest invitation.")]
    InvalidGuestInvitation,
}

fn has_control_chars(s: &str) -> bool {
    s.chars().any(|c| c.is_control())
}

fn parse_https_url(text: &str) -> Result<Url, JoinError> {
    if text.len() > MAX_INVITATION_BYTES || text.is_empty() {
        return Err(JoinError::InvalidLink);
    }
    let url = Url::parse(text).map_err(|_| JoinError::InvalidLink)?;
    if !url.scheme().eq_ignore_ascii_case("https") {
        return Err(JoinError::InvalidLink);
    }
    if url.host_str().map_or(true, |h| h.is_empty())
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return Err(JoinError::InvalidLink);
    }
    Ok(url)
}

fn origin_url_of(url: &Url) -> Result<Url, JoinError> {
    let host = url.host_str().ok_or(JoinError::InvalidLink)?;
    let mut origin = format!("https://{}", host.to_ascii_lowercase());
    if let Some(port) = url.port() {
        origin.push(':');
        origin.push_str(&port.to_string());
    }
    Url::parse(&origin).map_err(|_| JoinError::InvalidLink)
}

fn extract_single_nested_url(url: &Url) -> Result<String, JoinError> {
    let mut found: Option<String> = None;
    for (k, v) in url.query_pairs() {
        if k == "url" {
            if found.is_some() {
                return Err(JoinError::InvalidLink);
            }
            found = Some(v.into_owned());
        }
    }
    found.ok_or(JoinError::InvalidLink)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JoinTarget {
    pub invitation_url: Url,
    pub origin_url: Url,
    pub room_id: String,
    pub password: String,
}

impl JoinTarget {
    pub fn parse(text: &str, join_link_host: Option<&str>) -> Result<Self, JoinError> {
        let candidate = text.trim();
        if candidate.is_empty() || candidate.len() > MAX_INVITATION_BYTES {
            return Err(JoinError::InvalidLink);
        }
        let parsed = Url::parse(candidate).map_err(|_| JoinError::InvalidLink)?;
        let scheme = parsed.scheme().to_ascii_lowercase();
        if scheme == "conferenceguest" {
            if parsed.host_str().map(|h| h.to_ascii_lowercase()).as_deref() != Some("join")
                || !parsed.username().is_empty()
                || parsed.password().is_some()
            {
                return Err(JoinError::InvalidLink);
            }
            let nested = extract_single_nested_url(&parsed)?;
            return Self::parse_invitation(&nested);
        }

        if let Some(host_filter) = join_link_host {
            if scheme == "https"
                && parsed
                    .host_str()
                    .map(|h| h.eq_ignore_ascii_case(host_filter))
                    .unwrap_or(false)
                && parsed.username().is_empty()
                && parsed.password().is_some() == false
                && parsed.port().is_none()
                && parsed.path() == "/join"
            {
                let nested = extract_single_nested_url(&parsed)?;
                return Self::parse_invitation(&nested);
            }
        }

        Self::parse_invitation(candidate)
    }

    fn parse_invitation(text: &str) -> Result<Self, JoinError> {
        let invitation_url = parse_https_url(text)?;
        let room_id = invitation_url
            .path_segments()
            .and_then(|segs| segs.filter(|s| !s.is_empty()).last())
            .map(|s| s.to_string())
            .filter(|s| !s.is_empty())
            .ok_or(JoinError::InvalidLink)?;
        let origin_url = origin_url_of(&invitation_url)?;
        let password = invitation_url
            .query_pairs()
            .find(|(k, _)| k == "psw")
            .map(|(_, v)| v.into_owned())
            .unwrap_or_default();

        Ok(Self {
            invitation_url,
            origin_url,
            room_id,
            password,
        })
    }
}

/// Decodes the unpadded Base64 + XOR wire format used in guest invitation `psw` parameters.
pub fn decode_invitation_password(encoded: &str) -> Result<String, JoinError> {
    if encoded.is_empty() {
        return Ok(String::new());
    }
    let rem = encoded.len() % 4;
    let padded = if rem == 0 {
        encoded.to_string()
    } else {
        format!("{}{}", encoded, "=".repeat(4 - rem))
    };
    let data = STANDARD
        .decode(padded.as_bytes())
        .map_err(|_| JoinError::InvalidGuestInvitation)?;
    let (&first, rest) = data
        .split_first()
        .ok_or(JoinError::InvalidGuestInvitation)?;
    if !(48..=57).contains(&first) {
        return Err(JoinError::InvalidGuestInvitation);
    }
    let length = usize::from(first - 48);
    let mask = b"sberdevices-prefix";
    if rest.len() < length || length > mask.len() {
        return Err(JoinError::InvalidGuestInvitation);
    }
    let decoded_bytes: Vec<u8> = rest[..length]
        .iter()
        .enumerate()
        .map(|(i, b)| b ^ mask[i])
        .collect();
    String::from_utf8(decoded_bytes).map_err(|_| JoinError::InvalidGuestInvitation)
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuestInvitation {
    pub invitation_url: Url,
    pub origin: Url,
    pub room_id: String,
    pub password: String,
}

impl GuestInvitation {
    pub fn parse(text: &str) -> Result<Self, JoinError> {
        let trimmed = text.trim();
        let url = parse_https_url(trimmed).map_err(|_| JoinError::InvalidGuestInvitation)?;
        if url.fragment().is_some() {
            return Err(JoinError::InvalidGuestInvitation);
        }
        let segment = url
            .path_segments()
            .and_then(|segs| segs.filter(|s| !s.is_empty()).last())
            .ok_or(JoinError::InvalidGuestInvitation)?;
        let room_id = percent_decode_utf8(segment).ok_or(JoinError::InvalidGuestInvitation)?;
        if room_id.is_empty()
            || room_id == "."
            || room_id == ".."
            || room_id.contains('/')
            || room_id.contains('\\')
            || has_control_chars(&room_id)
        {
            return Err(JoinError::InvalidGuestInvitation);
        }

        let mut psw_values: Vec<String> = Vec::new();
        for (k, v) in url.query_pairs() {
            if k == "psw" {
                psw_values.push(v.into_owned());
            }
        }
        if psw_values.len() > 1 {
            return Err(JoinError::InvalidGuestInvitation);
        }
        let encoded_psw = psw_values.first().map(|s| s.as_str()).unwrap_or("");
        let password = decode_invitation_password(encoded_psw)?;
        let origin = origin_url_of(&url).map_err(|_| JoinError::InvalidGuestInvitation)?;
        Ok(Self {
            invitation_url: url,
            origin,
            room_id,
            password,
        })
    }
}

fn percent_decode_utf8(input: &str) -> Option<String> {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' {
            if i + 2 >= bytes.len() {
                return None;
            }
            let hi = (bytes[i + 1] as char).to_digit(16)? as u8;
            let lo = (bytes[i + 2] as char).to_digit(16)? as u8;
            out.push((hi << 4) | lo);
            i += 3;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8(out).ok()
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JamTarget {
    pub invitation_url: Url,
    pub origin_url: Url,
    pub jam_id: String,
}

impl JamTarget {
    pub fn parse(text: &str) -> Result<Self, JoinError> {
        let target = Self::parse_compatible_invitation(text)?;
        if target
            .origin_url
            .host_str()
            .map(|h| h.eq_ignore_ascii_case("rock.glowsoft.ru"))
            != Some(true)
            || target.jam_id != "test"
            || target.origin_url.port().is_some()
        {
            return Err(JoinError::InvalidJamLink);
        }
        Ok(target)
    }

    pub fn parse_compatible_invitation(text: &str) -> Result<Self, JoinError> {
        let url = parse_https_url(text).map_err(|_| JoinError::InvalidJamLink)?;
        if url.query().is_some() || url.fragment().is_some() {
            return Err(JoinError::InvalidJamLink);
        }
        let segments: Vec<&str> = url
            .path_segments()
            .map(|s| s.filter(|p| !p.is_empty()).collect())
            .unwrap_or_default();
        if segments.len() != 2 || segments[0] != "jams" {
            return Err(JoinError::InvalidJamLink);
        }
        let jam_id = segments[1].to_string();
        if url.path() != format!("/jams/{jam_id}")
            || jam_id.len() > 128
            || !jam_id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        {
            return Err(JoinError::InvalidJamLink);
        }
        let origin_url = origin_url_of(&url).map_err(|_| JoinError::InvalidJamLink)?;
        Ok(Self {
            invitation_url: url,
            origin_url,
            jam_id,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TelemostTarget {
    pub invitation_url: Url,
    pub room_id: String,
}

impl TelemostTarget {
    pub fn parse(text: &str) -> Result<Self, JoinError> {
        let url = parse_https_url(text)?;
        let host = url.host_str().ok_or(JoinError::InvalidLink)?.to_ascii_lowercase();
        if !TELEMOST_HOSTS.contains(&host.as_str())
            || url.port().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
        {
            return Err(JoinError::InvalidLink);
        }
        let segments: Vec<&str> = url.path_segments().map(|s| s.collect()).unwrap_or_default();
        if segments.len() != 2 || segments[0] != "j" {
            return Err(JoinError::InvalidLink);
        }
        let room = segments[1].to_string();
        if room.is_empty()
            || room == "."
            || room == ".."
            || room.contains('%')
            || room.contains('#')
            || has_control_chars(&room)
        {
            return Err(JoinError::InvalidLink);
        }
        Ok(Self {
            invitation_url: url,
            room_id: room,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TrueConfTarget {
    pub invitation_url: Url,
    pub origin_url: Url,
    pub room_id: String,
}

impl TrueConfTarget {
    pub fn parse(text: &str) -> Result<Self, JoinError> {
        let target = JoinTarget::parse(text, None)?;
        let segments: Vec<&str> = target
            .invitation_url
            .path_segments()
            .map(|s| s.filter(|p| !p.is_empty()).collect())
            .unwrap_or_default();
        if segments.len() != 2 || segments[0] != "c" {
            return Err(JoinError::InvalidLink);
        }
        let room = segments[1].to_string();
        if room.is_empty()
            || room == "."
            || room == ".."
            || room.len() > 256
            || room.contains('/')
            || room.contains('%')
            || room.contains('#')
            || has_control_chars(&room)
        {
            return Err(JoinError::InvalidLink);
        }
        Ok(Self {
            invitation_url: target.invitation_url,
            origin_url: target.origin_url,
            room_id: room,
        })
    }

    pub fn description_url(&self) -> Url {
        let mut url = self.origin_url.clone();
        url.set_path(&format!("/api/v4/conferences/{}", self.room_id));
        url.set_query(Some("url_type=fixed"));
        url
    }

    pub fn invitation_password(&self) -> Option<String> {
        for name in ["password", "psw"] {
            if let Some((_, v)) = self
                .invitation_url
                .query_pairs()
                .find(|(k, v)| k == name && !v.is_empty())
            {
                return Some(v.into_owned());
            }
        }
        None
    }

    pub fn supports_browser(&self, json_bytes: &[u8], allow_authenticated: bool) -> bool {
        #[derive(Deserialize)]
        struct Envelope {
            conference: Conference,
        }
        #[derive(Deserialize)]
        struct Conference {
            id: String,
            web_client_url: Option<String>,
            url: Option<String>,
            allow_guests: bool,
        }
        let Ok(value) = serde_json::from_slice::<Envelope>(json_bytes) else {
            return false;
        };
        if value.conference.id != self.room_id
            || !(value.conference.allow_guests || allow_authenticated)
        {
            return false;
        }
        let is_same_origin = |candidate: &Url, expected_path: &str| -> bool {
            candidate.scheme().eq_ignore_ascii_case("https")
                && candidate
                    .host_str()
                    .map(|h| h.eq_ignore_ascii_case(self.origin_url.host_str().unwrap_or("")))
                    .unwrap_or(false)
                && candidate.port_or_known_default() == self.origin_url.port_or_known_default()
                && candidate.username().is_empty()
                && candidate.password().is_none()
                && candidate.path() == expected_path
        };

        if let Some(raw_browser) = value.conference.web_client_url {
            let Ok(browser) = self.origin_url.join(&raw_browser) else {
                return false;
            };
            return is_same_origin(&browser, &format!("/webrtc/{}", self.room_id));
        }
        if let Some(raw_url) = value.conference.url {
            let Ok(conference_url) = self.origin_url.join(&raw_url) else {
                return false;
            };
            return is_same_origin(&conference_url, &format!("/c/{}", self.room_id));
        }
        false
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum JoinDestination {
    Jam(JamTarget),
    Guest(JoinTarget),
    Telemost(TelemostTarget),
    Trueconf(TrueConfTarget),
}

impl JoinDestination {
    pub fn invitation_url(&self) -> &Url {
        match self {
            Self::Jam(t) => &t.invitation_url,
            Self::Guest(t) => &t.invitation_url,
            Self::Telemost(t) => &t.invitation_url,
            Self::Trueconf(t) => &t.invitation_url,
        }
    }

    pub fn engine_kind(&self) -> MeetingEngineKind {
        match self {
            Self::Jam(_) => MeetingEngineKind::Community,
            Self::Guest(_) => MeetingEngineKind::Guest,
            Self::Telemost(_) => MeetingEngineKind::Telemost,
            Self::Trueconf(_) => MeetingEngineKind::Trueconf,
        }
    }

    pub fn room_identifier(&self) -> &str {
        match self {
            Self::Jam(t) => &t.jam_id,
            Self::Guest(t) => &t.room_id,
            Self::Telemost(t) => &t.room_id,
            Self::Trueconf(t) => &t.room_id,
        }
    }

    pub fn parse(text: &str, join_link_host: Option<&str>) -> Result<Self, JoinError> {
        Self::parse_depth(text, join_link_host, 0)
    }

    fn parse_depth(
        text: &str,
        join_link_host: Option<&str>,
        depth: usize,
    ) -> Result<Self, JoinError> {
        let candidate = text.trim();
        if candidate.is_empty() || candidate.len() > MAX_INVITATION_BYTES {
            return Err(JoinError::InvalidLink);
        }
        let url = Url::parse(candidate).map_err(|_| JoinError::InvalidLink)?;
        if url.scheme().eq_ignore_ascii_case("conferenceguest") {
            if depth != 0
                || url.host_str().map(|h| h.to_ascii_lowercase()).as_deref() != Some("join")
                || !url.username().is_empty()
                || url.password().is_some()
            {
                return Err(JoinError::InvalidLink);
            }
            let nested = extract_single_nested_url(&url)?;
            return Self::parse_depth(&nested, join_link_host, depth + 1);
        }

        if let Some(link_host) = join_link_host {
            if depth <= 1
                && url.scheme().eq_ignore_ascii_case("https")
                && url
                    .host_str()
                    .map(|h| h.eq_ignore_ascii_case(link_host))
                    .unwrap_or(false)
                && url.path() == "/join"
                && url.username().is_empty()
                && url.password().is_none()
            {
                let nested = extract_single_nested_url(&url)?;
                return Self::parse_depth(&nested, None, depth + 1);
            }
        }

        if let Some(host) = url.host_str() {
            let lower = host.to_ascii_lowercase();
            let hosts: HashSet<&str> = TELEMOST_HOSTS.into_iter().collect();
            if hosts.contains(lower.as_str()) {
                return Ok(Self::Telemost(TelemostTarget::parse(candidate)?));
            }
            if lower == "rock.glowsoft.ru" {
                return Ok(Self::Jam(JamTarget::parse(candidate)?));
            }
        }

        Ok(Self::Guest(JoinTarget::parse(candidate, join_link_host)?))
    }

    pub fn verified(invitation: &Url, engine: MeetingEngineKind) -> Result<Self, JoinError> {
        let s = invitation.as_str();
        match engine {
            MeetingEngineKind::Guest => Ok(Self::Guest(JoinTarget::parse(s, None)?)),
            MeetingEngineKind::Community => {
                Ok(Self::Jam(JamTarget::parse_compatible_invitation(s)?))
            }
            MeetingEngineKind::Telemost => Ok(Self::Telemost(TelemostTarget::parse(s)?)),
            MeetingEngineKind::Trueconf => Ok(Self::Trueconf(TrueConfTarget::parse(s)?)),
        }
    }

    pub fn resolve(
        invitation: &Url,
        detection: &MeetingEngineDetection,
        known_engine: Option<MeetingEngineKind>,
    ) -> Result<Option<Self>, JoinError> {
        match detection {
            MeetingEngineDetection::Verified(MeetingEngineEvidence::Guest { .. }) => {
                Self::verified(invitation, MeetingEngineKind::Guest).map(Some)
            }
            MeetingEngineDetection::Verified(MeetingEngineEvidence::Community) => {
                Self::verified(invitation, MeetingEngineKind::Community).map(Some)
            }
            MeetingEngineDetection::Verified(MeetingEngineEvidence::Telemost) => {
                Self::verified(invitation, MeetingEngineKind::Telemost).map(Some)
            }
            MeetingEngineDetection::Verified(MeetingEngineEvidence::Trueconf) => {
                Self::verified(invitation, MeetingEngineKind::Trueconf).map(Some)
            }
            MeetingEngineDetection::Ambiguous => known_engine
                .map(|engine| Self::verified(invitation, engine))
                .transpose(),
            MeetingEngineDetection::Unknown => match known_engine {
                Some(engine) => Self::verified(invitation, engine).map(Some),
                None => Self::parse(invitation.as_str(), None).map(Some),
            },
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct MeetingRoomIdentity {
    pub origin: String,
    pub room: String,
    pub engine: MeetingEngineKind,
}

impl MeetingRoomIdentity {
    pub fn from_url(url: &Url, engine: Option<MeetingEngineKind>) -> Option<Self> {
        let target = JoinTarget::parse(url.as_str(), None).ok()?;
        let resolved_engine = engine.unwrap_or_else(|| {
            JoinDestination::parse(url.as_str(), None)
                .map(|d| d.engine_kind())
                .unwrap_or(MeetingEngineKind::Guest)
        });
        let mut origin_url = target.origin_url.clone();
        if resolved_engine == MeetingEngineKind::Telemost {
            if let Some(host) = origin_url.host_str() {
                if TELEMOST_HOSTS.contains(&host.to_ascii_lowercase().as_str()) {
                    let _ = origin_url.set_host(Some("telemost.yandex.ru"));
                }
            }
        }
        let origin_str = origin_url.as_str().trim_end_matches('/').to_string();
        Some(Self {
            origin: origin_str,
            room: target.room_id,
            engine: resolved_engine,
        })
    }

    pub fn workspace_key(&self) -> String {
        let joined = format!("{}\u{1F}{}\u{1F}{}", self.engine.as_str(), self.origin, self.room);
        let digest = Sha256::digest(joined.as_bytes());
        hex::encode(digest)
    }

    pub fn display_details(&self) -> String {
        if let Ok(u) = Url::parse(&self.origin) {
            if let Some(host) = u.host_str() {
                let website = match u.port() {
                    Some(p) => format!("{host}:{p}"),
                    None => host.to_string(),
                };
                return format!("{website} · {}", self.room);
            }
        }
        format!("{} · {}", self.origin, self.room)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_public_test_jam_and_handoff_deep_link() {
        let dest = JoinDestination::parse("https://rock.glowsoft.ru/jams/test", None).unwrap();
        assert_eq!(dest.engine_kind(), MeetingEngineKind::Community);
        assert_eq!(dest.room_identifier(), "test");

        let deep = "conferenceguest://join?url=https%3A%2F%2Frock.glowsoft.ru%2Fjams%2Ftest";
        let dest2 = JoinDestination::parse(deep, None).unwrap();
        assert_eq!(dest, dest2);
    }

    #[test]
    fn decodes_guest_xor_password() {
        let raw_pw = b"jam123";
        let mask = b"sberdevices-prefix";
        let mut payload = vec![b'0' + raw_pw.len() as u8];
        for (i, b) in raw_pw.iter().enumerate() {
            payload.push(b ^ mask[i]);
        }
        let encoded = STANDARD.encode(&payload).trim_end_matches('=').to_string();
        let decoded = decode_invitation_password(&encoded).unwrap();
        assert_eq!(decoded, "jam123");

        let inv_url = format!("https://meet.example.com/calls/room-42?psw={encoded}");
        let guest = GuestInvitation::parse(&inv_url).unwrap();
        assert_eq!(guest.room_id, "room-42");
        assert_eq!(guest.password, "jam123");
    }

    #[test]
    fn parses_telemost_and_trueconf_with_browser_contract() {
        let tm = JoinDestination::parse("https://telemost.360.yandex.ru/j/1234567890", None).unwrap();
        assert_eq!(tm.engine_kind(), MeetingEngineKind::Telemost);
        assert_eq!(tm.room_identifier(), "1234567890");

        let tc = TrueConfTarget::parse("https://vc.corp.example/c/standup?psw=secret").unwrap();
        assert_eq!(tc.room_id, "standup");
        assert_eq!(tc.invitation_password().as_deref(), Some("secret"));
        let json = br#"{"conference":{"id":"standup","web_client_url":"https://vc.corp.example/webrtc/standup","allow_guests":true}}"#;
        assert!(tc.supports_browser(json, false));
        let evil_json = br#"{"conference":{"id":"standup","web_client_url":"https://evil.example/webrtc/standup","allow_guests":true}}"#;
        assert!(!tc.supports_browser(evil_json, false));
    }

    #[test]
    fn ambiguous_detection_requires_known_engine() {
        let url = Url::parse("https://host.example/c/room1").unwrap();
        assert_eq!(
            JoinDestination::resolve(&url, &MeetingEngineDetection::Ambiguous, None).unwrap(),
            None
        );
        let resolved = JoinDestination::resolve(
            &url,
            &MeetingEngineDetection::Ambiguous,
            Some(MeetingEngineKind::Trueconf),
        )
        .unwrap()
        .unwrap();
        assert_eq!(resolved.engine_kind(), MeetingEngineKind::Trueconf);
    }
}
