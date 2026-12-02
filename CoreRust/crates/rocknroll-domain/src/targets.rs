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
    Jitsi,
}

impl MeetingEngineKind {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Guest => "guest",
            Self::Community => "community",
            Self::Telemost => "telemost",
            Self::Trueconf => "trueconf",
            Self::Jitsi => "jitsi",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "guest" => Some(Self::Guest),
            "community" => Some(Self::Community),
            "telemost" => Some(Self::Telemost),
            "trueconf" => Some(Self::Trueconf),
            "jitsi" => Some(Self::Jitsi),
            _ => None,
        }
    }

    pub fn persistence_hint(&self) -> Option<Self> {
        match self {
            Self::Telemost | Self::Trueconf | Self::Jitsi => None,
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
    Jitsi,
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
pub struct JitsiTarget {
    pub invitation_url: Url,
    pub origin_url: Url,
    pub base_path: String,
    pub room_id: String,
    pub jwt: Option<String>,
    pub invitation_password: Option<String>,
}

impl JitsiTarget {
    pub fn muc_room_name(&self) -> String {
        self.room_id.to_ascii_lowercase()
    }

    pub fn config_base_url(&self) -> Url {
        let mut url = self.origin_url.clone();
        url.set_path(&self.base_path);
        url
    }

    pub fn config_candidate_urls(&self) -> Vec<Url> {
        let mut out = Vec::new();
        if !self.base_path.is_empty() {
            let mut sub = self.origin_url.clone();
            sub.set_path(&format!("{}/config.js", self.base_path));
            out.push(sub);
        }
        let mut root = self.origin_url.clone();
        root.set_path("/config.js");
        if !out.contains(&root) {
            out.push(root);
        }
        out
    }

    pub fn parse(text: &str) -> Result<Self, JoinError> {
        let target = JoinTarget::parse(text, None)?;
        let url = target.invitation_url;
        let segments: Vec<&str> = url
            .path_segments()
            .map(|s| s.filter(|p| !p.is_empty()).collect())
            .unwrap_or_default();
        let Some(&last) = segments.last() else {
            return Err(JoinError::InvalidLink);
        };
        let is_valid_seg = |seg: &str| {
            !seg.is_empty()
                && seg != "."
                && seg != ".."
                && seg.len() <= 256
                && !seg.contains('/')
                && !seg.contains('\\')
                && !seg.contains('%')
                && !seg.contains('#')
                && !has_control_chars(seg)
        };
        if !segments.iter().all(|s| is_valid_seg(s)) {
            return Err(JoinError::InvalidLink);
        }
        let base_path = if segments.len() > 1 {
            format!("/{}", segments[..segments.len() - 1].join("/"))
        } else {
            String::new()
        };
        let jwt = url
            .query_pairs()
            .find(|(k, v)| k == "jwt" && !v.is_empty())
            .map(|(_, v)| v.into_owned());
        let invitation_password = ["password", "psw"].iter().find_map(|key| {
            url.query_pairs()
                .find(|(k, v)| k == *key && !v.is_empty())
                .map(|(_, v)| v.into_owned())
        });
        let room_id = last.to_string();

        Ok(Self {
            invitation_url: url,
            origin_url: target.origin_url,
            base_path,
            room_id,
            jwt,
            invitation_password,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JitsiServerConfig {
    pub config_base_url: Url,
    pub domain: String,
    pub anonymous_domain: Option<String>,
    pub muc_domain: String,
    pub focus_domain: String,
    pub bosh_url: Option<Url>,
    pub websocket_url: Option<Url>,
    pub prefer_bosh: bool,
    pub stun_servers: Vec<String>,
    pub source_name_signaling: bool,
    pub prefer_sctp: bool,
}

fn strip_js_comments_preserving_strings(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let chars: Vec<char> = input.chars().collect();
    let mut i = 0;
    let mut quote: Option<char> = None;
    let mut escaped = false;

    while i < chars.len() {
        let c = chars[i];
        if let Some(q) = quote {
            out.push(c);
            if escaped {
                escaped = false;
            } else if c == '\\' {
                escaped = true;
            } else if c == q {
                quote = None;
            }
            i += 1;
            continue;
        }
        if c == '\'' || c == '"' {
            quote = Some(c);
            out.push(c);
            i += 1;
            continue;
        }
        if c == '/' && i + 1 < chars.len() {
            if chars[i + 1] == '/' {
                i += 2;
                while i < chars.len() && chars[i] != '\n' && chars[i] != '\r' {
                    i += 1;
                }
                continue;
            } else if chars[i + 1] == '*' {
                i += 2;
                while i + 1 < chars.len() && !(chars[i] == '*' && chars[i + 1] == '/') {
                    i += 1;
                }
                i = (i + 2).min(chars.len());
                out.push(' ');
                continue;
            }
        }
        out.push(c);
        i += 1;
    }
    out
}

fn extract_balanced_braces(text: &str, open_byte_idx: usize) -> Option<&str> {
    let mut depth = 0usize;
    let mut quote: Option<char> = None;
    let mut escaped = false;
    let slice = &text[open_byte_idx..];
    for (rel_idx, ch) in slice.char_indices() {
        if let Some(q) = quote {
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == q {
                quote = None;
            }
        } else if ch == '\'' || ch == '"' {
            quote = Some(ch);
        } else if ch == '{' {
            depth += 1;
        } else if ch == '}' {
            depth -= 1;
            if depth == 0 {
                return Some(&slice[1..rel_idx]);
            }
        }
    }
    None
}

fn find_last_assignment_brace<'a>(text: &'a str, lhs: &str) -> Option<&'a str> {
    let mut pos = 0usize;
    let mut found: Option<&'a str> = None;
    while let Some(idx) = text[pos..].find(lhs) {
        let abs = pos + idx;
        let prev_ok = abs == 0
            || matches!(
                text[..abs].chars().next_back(),
                Some(c) if c.is_whitespace() || c == ';' || c == '{'
            );
        if prev_ok {
            let after = &text[abs + lhs.len()..];
            let trimmed = after.trim_start();
            if let Some(rest) = trimmed.strip_prefix('=') {
                let rest_trim = rest.trim_start();
                if rest_trim.starts_with('{') {
                    let brace_offset = text.len() - rest_trim.len();
                    if let Some(body) = extract_balanced_braces(text, brace_offset) {
                        found = Some(body);
                    }
                }
            }
        }
        pos = abs + lhs.len();
    }
    found
}

fn find_first_object_prop<'a>(text: &'a str, key: &str) -> Option<&'a str> {
    let mut pos = 0usize;
    while let Some(idx) = text[pos..].find(key) {
        let abs = pos + idx;
        let prev_ok = abs == 0
            || matches!(
                text[..abs].chars().next_back(),
                Some(c) if c.is_whitespace() || c == ',' || c == '{'
            );
        if prev_ok {
            let after = text[abs + key.len()..].trim_start();
            if let Some(rest) = after.strip_prefix(':') {
                let rest_trim = rest.trim_start();
                if rest_trim.starts_with('{') {
                    let brace_offset = text.len() - rest_trim.len();
                    return extract_balanced_braces(text, brace_offset);
                }
            }
        }
        pos = abs + key.len();
    }
    None
}

fn eval_js_string_expr(expr: &str, vars: &[(&str, &str)]) -> Option<String> {
    let mut out = String::new();
    let mut parsed_any = false;
    let mut rest = expr.trim_start();

    while !rest.is_empty() {
        let first = rest.chars().next()?;
        if first == '\'' || first == '"' {
            let quote = first;
            let mut chars = rest[1..].char_indices();
            let mut part = String::new();
            let mut escaped = false;
            let mut end_idx = None;
            for (idx, ch) in &mut chars {
                if escaped {
                    part.push(ch);
                    escaped = false;
                } else if ch == '\\' {
                    escaped = true;
                } else if ch == quote {
                    end_idx = Some(1 + idx + ch.len_utf8());
                    break;
                } else {
                    part.push(ch);
                }
            }
            let consumed = end_idx?;
            out.push_str(&part);
            parsed_any = true;
            rest = &rest[consumed..];
        } else if first.is_ascii_alphabetic() || first == '_' {
            let len = rest
                .find(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
                .unwrap_or(rest.len());
            let ident = &rest[..len];
            let (_, val) = vars.iter().find(|(k, _)| *k == ident)?;
            out.push_str(val);
            parsed_any = true;
            rest = &rest[len..];
        } else {
            return if parsed_any { Some(out) } else { None };
        }

        rest = rest.trim_start();
        if let Some(after_plus) = rest.strip_prefix('+') {
            rest = after_plus.trim_start();
            continue;
        }
        break;
    }
    if parsed_any {
        Some(out)
    } else {
        None
    }
}

fn extract_js_prop_string(text: &str, key: &str, vars: &[(&str, &str)]) -> Option<String> {
    let mut pos = 0usize;
    let mut found = None;
    while let Some(idx) = text[pos..].find(key) {
        let abs = pos + idx;
        let prev_ok = abs == 0
            || matches!(
                text[..abs].chars().next_back(),
                Some(c) if c.is_whitespace() || c == ',' || c == '{'
            );
        if prev_ok {
            let after = text[abs + key.len()..].trim_start();
            if let Some(rest) = after.strip_prefix(':') {
                if let Some(val) = eval_js_string_expr(rest, vars) {
                    found = Some(val);
                }
            }
        }
        pos = abs + key.len();
    }
    found
}

fn extract_js_assigned_string(text: &str, lhs: &str, vars: &[(&str, &str)]) -> Option<String> {
    let mut pos = 0usize;
    let mut found = None;
    while let Some(idx) = text[pos..].find(lhs) {
        let abs = pos + idx;
        let prev_ok = abs == 0
            || matches!(
                text[..abs].chars().next_back(),
                Some(c) if c.is_whitespace() || c == ';' || c == '{'
            );
        if prev_ok {
            let after = text[abs + lhs.len()..].trim_start();
            if let Some(rest) = after.strip_prefix('=') {
                if !rest.starts_with('=') {
                    if let Some(val) = eval_js_string_expr(rest, vars) {
                        found = Some(val);
                    }
                }
            }
        }
        pos = abs + lhs.len();
    }
    found
}

fn extract_js_var_string(text: &str, name: &str) -> Option<String> {
    for kw in ["var ", "let ", "const "] {
        let needle = format!("{kw}{name}");
        if let Some(val) = extract_js_assigned_string(text, &needle, &[]) {
            return Some(val);
        }
    }
    None
}

fn extract_js_bool(text: &str, needle: &str, sep: char) -> Option<bool> {
    let mut pos = 0usize;
    let mut found = None;
    while let Some(idx) = text[pos..].find(needle) {
        let abs = pos + idx;
        let prev_ok = abs == 0
            || matches!(
                text[..abs].chars().next_back(),
                Some(c) if c.is_whitespace() || c == ';' || c == ',' || c == '{'
            );
        if prev_ok {
            let after = text[abs + needle.len()..].trim_start();
            if let Some(rest) = after.strip_prefix(sep) {
                let val_trim = rest.trim_start();
                if val_trim.starts_with("true") {
                    found = Some(true);
                } else if val_trim.starts_with("false") {
                    found = Some(false);
                }
            }
        }
        pos = abs + needle.len();
    }
    found
}

fn valid_jitsi_domain(raw: &str) -> Option<String> {
    let trimmed = raw.trim().to_ascii_lowercase();
    if trimmed.is_empty()
        || trimmed.len() > 253
        || !trimmed.contains('.')
        || trimmed
            .chars()
            .any(|c| c.is_whitespace() || matches!(c, '/' | '?' | '#' | '@' | ':' | '\\'))
    {
        return None;
    }
    Some(trimmed)
}

fn resolve_jitsi_endpoint_url(
    raw: &str,
    base_url: &Url,
    default_scheme: &str,
    allowed_schemes: &[&str],
) -> Option<Url> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 2048 {
        return None;
    }
    let candidate = if trimmed.starts_with("//") {
        format!("{default_scheme}:{trimmed}")
    } else if trimmed.starts_with('/') {
        let mut u = base_url.clone();
        let _ = u.set_scheme(default_scheme);
        u.set_path(trimmed);
        u.set_query(None);
        u.set_fragment(None);
        u.into()
    } else if !trimmed.contains("://") {
        let mut u = base_url.clone();
        let _ = u.set_scheme(default_scheme);
        let prefix = if u.path().ends_with('/') {
            u.path().to_string()
        } else {
            format!("{}/", u.path())
        };
        u.set_path(&format!("{prefix}{trimmed}"));
        u.set_query(None);
        u.set_fragment(None);
        u.into()
    } else {
        trimmed.to_string()
    };

    let url = Url::parse(&candidate).ok()?;
    let scheme = url.scheme().to_ascii_lowercase();
    if !allowed_schemes.contains(&scheme.as_str())
        || url.host_str().map_or(true, |h| h.is_empty())
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    Some(url)
}

pub fn parse_jitsi_config_js(bytes: &[u8], base_url: &Url) -> Option<JitsiServerConfig> {
    if bytes.len() > 524_288 || bytes.is_empty() {
        return None;
    }
    let raw = std::str::from_utf8(bytes).ok()?;
    let stripped = strip_js_comments_preserving_strings(raw);
    let subdir = extract_js_var_string(&stripped, "subdir")
        .map(|s| if s.starts_with("<!--") { String::new() } else { s })
        .unwrap_or_default();
    let subdomain = extract_js_var_string(&stripped, "subdomain")
        .map(|s| if s.starts_with("<!--") { String::new() } else { s })
        .unwrap_or_default();
    let vars = [
        ("subdir", subdir.as_str()),
        ("subdomain", subdomain.as_str()),
    ];

    let config_body = find_last_assignment_brace(&stripped, "config").unwrap_or("");
    let hosts_body = find_last_assignment_brace(&stripped, "config.hosts")
        .or_else(|| find_first_object_prop(config_body, "hosts"))
        .unwrap_or("");

    let domain = extract_js_assigned_string(&stripped, "config.hosts.domain", &vars)
        .or_else(|| extract_js_prop_string(hosts_body, "domain", &vars))
        .and_then(|s| valid_jitsi_domain(&s))?;
    let muc_domain = extract_js_assigned_string(&stripped, "config.hosts.muc", &vars)
        .or_else(|| extract_js_prop_string(hosts_body, "muc", &vars))
        .and_then(|s| valid_jitsi_domain(&s))?;
    let anonymous_domain =
        extract_js_assigned_string(&stripped, "config.hosts.anonymousdomain", &vars)
            .or_else(|| extract_js_prop_string(hosts_body, "anonymousdomain", &vars))
            .and_then(|s| valid_jitsi_domain(&s));
    let focus_domain = extract_js_assigned_string(&stripped, "config.hosts.focus", &vars)
        .or_else(|| extract_js_prop_string(hosts_body, "focus", &vars))
        .and_then(|s| valid_jitsi_domain(&s))
        .unwrap_or_else(|| format!("focus.{domain}"));

    let bosh_url = extract_js_assigned_string(&stripped, "config.bosh", &vars)
        .or_else(|| extract_js_prop_string(config_body, "bosh", &vars))
        .and_then(|s| resolve_jitsi_endpoint_url(&s, base_url, "https", &["https"]));
    let websocket_url = extract_js_assigned_string(&stripped, "config.websocket", &vars)
        .or_else(|| extract_js_prop_string(config_body, "websocket", &vars))
        .and_then(|s| resolve_jitsi_endpoint_url(&s, base_url, "wss", &["wss"]));

    if bosh_url.is_none() && websocket_url.is_none() {
        return None;
    }

    let prefer_bosh = extract_js_bool(&stripped, "config.preferBosh", '=')
        .or_else(|| extract_js_bool(config_body, "preferBosh", ':'))
        .unwrap_or(false);
    let bridge_body = find_last_assignment_brace(&stripped, "config.bridgeChannel")
        .or_else(|| find_first_object_prop(config_body, "bridgeChannel"))
        .unwrap_or("");
    let prefer_sctp = extract_js_bool(&stripped, "config.bridgeChannel.preferSctp", '=')
        .or_else(|| extract_js_bool(bridge_body, "preferSctp", ':'))
        .unwrap_or(false);
    let flags_body = find_last_assignment_brace(&stripped, "config.flags")
        .or_else(|| find_first_object_prop(config_body, "flags"))
        .unwrap_or("");
    let source_name_signaling = extract_js_bool(&stripped, "config.flags.sourceNameSignaling", '=')
        .or_else(|| extract_js_bool(flags_body, "sourceNameSignaling", ':'))
        .unwrap_or(true);

    let p2p_body = find_last_assignment_brace(&stripped, "config.p2p")
        .or_else(|| find_first_object_prop(config_body, "p2p"))
        .unwrap_or("");
    let mut stun_servers = Vec::new();
    let mut pos = 0usize;
    while let Some(idx) = p2p_body[pos..].find("urls") {
        let abs = pos + idx;
        let after = p2p_body[abs + 4..].trim_start();
        if let Some(rest) = after.strip_prefix(':') {
            if let Some(val) = eval_js_string_expr(rest, &vars) {
                let t = val.trim().to_string();
                if (t.starts_with("stun:")
                    || t.starts_with("stuns:")
                    || t.starts_with("turn:")
                    || t.starts_with("turns:"))
                    && !stun_servers.contains(&t)
                {
                    stun_servers.push(t);
                }
            }
        }
        pos = abs + 4;
    }

    Some(JitsiServerConfig {
        config_base_url: base_url.clone(),
        domain,
        anonymous_domain,
        muc_domain,
        focus_domain,
        bosh_url,
        websocket_url,
        prefer_bosh,
        stun_servers,
        source_name_signaling,
        prefer_sctp,
    })
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum JoinDestination {
    Jam(JamTarget),
    Guest(JoinTarget),
    Telemost(TelemostTarget),
    Trueconf(TrueConfTarget),
    Jitsi(JitsiTarget),
}

impl JoinDestination {
    pub fn invitation_url(&self) -> &Url {
        match self {
            Self::Jam(t) => &t.invitation_url,
            Self::Guest(t) => &t.invitation_url,
            Self::Telemost(t) => &t.invitation_url,
            Self::Trueconf(t) => &t.invitation_url,
            Self::Jitsi(t) => &t.invitation_url,
        }
    }

    pub fn engine_kind(&self) -> MeetingEngineKind {
        match self {
            Self::Jam(_) => MeetingEngineKind::Community,
            Self::Guest(_) => MeetingEngineKind::Guest,
            Self::Telemost(_) => MeetingEngineKind::Telemost,
            Self::Trueconf(_) => MeetingEngineKind::Trueconf,
            Self::Jitsi(_) => MeetingEngineKind::Jitsi,
        }
    }

    pub fn room_identifier(&self) -> &str {
        match self {
            Self::Jam(t) => &t.jam_id,
            Self::Guest(t) => &t.room_id,
            Self::Telemost(t) => &t.room_id,
            Self::Trueconf(t) => &t.room_id,
            Self::Jitsi(t) => &t.room_id,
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
            MeetingEngineKind::Jitsi => Ok(Self::Jitsi(JitsiTarget::parse(s)?)),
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
            MeetingEngineDetection::Verified(MeetingEngineEvidence::Jitsi) => {
                Self::verified(invitation, MeetingEngineKind::Jitsi).map(Some)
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

    #[test]
    fn parses_jitsi_targets_and_config_js_variants() {
        let sp = JitsiTarget::parse("https://jitsi.speechpro.com/DK5").unwrap();
        assert_eq!(sp.room_id, "DK5");
        assert_eq!(sp.muc_room_name(), "dk5");
        assert_eq!(sp.base_path, "");

        let kc = JitsiTarget::parse("https://kachat.app/jitsi/test?jwt=abc&psw=pw").unwrap();
        assert_eq!(kc.room_id, "test");
        assert_eq!(kc.base_path, "/jitsi");
        assert_eq!(kc.jwt.as_deref(), Some("abc"));
        assert_eq!(kc.invitation_password.as_deref(), Some("pw"));
        assert_eq!(kc.config_candidate_urls().len(), 2);

        let sp_js = br#"
        var subdir = '';
        var subdomain = '';
        var config = {
            hosts: {
                domain: 'jitsi.speechpro.com',
                anonymousdomain: 'guest.jitsi.speechpro.com',
                muc: 'conference.' + subdomain + 'jitsi.speechpro.com',
            },
            bosh: 'https://jitsi.speechpro.com/' + subdir + 'http-bind',
            p2p: { stunServers: [ { urls: 'stun:jitsi.speechpro.com:3478' } ] }
        };
        "#;
        let parsed_sp =
            parse_jitsi_config_js(sp_js, &Url::parse("https://jitsi.speechpro.com").unwrap())
                .unwrap();
        assert_eq!(parsed_sp.domain, "jitsi.speechpro.com");
        assert_eq!(
            parsed_sp.anonymous_domain.as_deref(),
            Some("guest.jitsi.speechpro.com")
        );
        assert_eq!(
            parsed_sp.bosh_url.as_ref().map(|u| u.as_str()),
            Some("https://jitsi.speechpro.com/http-bind")
        );
        assert_eq!(parsed_sp.stun_servers, vec!["stun:jitsi.speechpro.com:3478"]);

        let kc_js = br#"
        var config = {};
        config.hosts = {};
        config.hosts.domain = 'meet.jitsi';
        var subdir = '';
        config.hosts.muc = 'muc.meet.jitsi';
        config.bosh = 'https://kachat.app/jitsi/' + subdir + 'http-bind';
        config.websocket = 'wss://kachat.app/jitsi/' + subdir + 'xmpp-websocket';
        config.hosts.focus = 'focus.meet.jitsi';
        "#;
        let parsed_kc =
            parse_jitsi_config_js(kc_js, &Url::parse("https://kachat.app/jitsi").unwrap())
                .unwrap();
        assert_eq!(parsed_kc.domain, "meet.jitsi");
        assert_eq!(parsed_kc.muc_domain, "muc.meet.jitsi");
        assert_eq!(parsed_kc.focus_domain, "focus.meet.jitsi");
        assert_eq!(
            parsed_kc.websocket_url.as_ref().map(|u| u.as_str()),
            Some("wss://kachat.app/jitsi/xmpp-websocket")
        );
    }
}
