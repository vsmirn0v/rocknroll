use crate::targets::{JoinTarget, TelemostTarget, TrueConfTarget};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use url::Url;

const MAX_FIELD_BYTES: usize = 32_768;
const MAX_LINKS_PER_EVENT: usize = 12;

const IGNORED_STATIC_EXTENSIONS: &[&str] = &[
    "png", "jpg", "jpeg", "gif", "webp", "svg", "ico", "bmp", "heic", "tiff", "pdf", "zip", "gz",
    "tgz", "tar", "rar", "7z", "dmg", "pkg", "exe", "msi", "mp3", "mp4", "mov", "m4v", "m4a",
    "wav", "ogg", "webm", "avi", "mkv", "css", "js", "mjs", "map", "json", "xml", "ics", "vcf",
    "csv", "txt", "md", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "pages", "numbers",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum CalendarLinkSource {
    EventUrl,
    Location,
    Notes,
    Title,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CalendarLinkGroup {
    pub source: CalendarLinkSource,
    pub links: Vec<Url>,
}

/// Host- and engine-agnostic calendar link extraction.
/// Extracts all formal HTTPS room URLs (plus `conferenceguest://join?...` handoff URLs)
/// ordered by field priority (`EventUrl -> Location -> Notes -> Title`) so engine detectors
/// can verify protocol support without maintaining a hardcoded hostname allowlist.
pub fn extract_calendar_link_groups(
    url: Option<&str>,
    location: Option<&str>,
    notes: Option<&str>,
    title: Option<&str>,
) -> Vec<CalendarLinkGroup> {
    let fields = [
        (
            CalendarLinkSource::EventUrl,
            url.map(|u| vec![u.trim().to_string()]).unwrap_or_default(),
        ),
        (CalendarLinkSource::Location, scan_urls(location)),
        (CalendarLinkSource::Notes, scan_urls(notes)),
        (CalendarLinkSource::Title, scan_urls(title)),
    ];

    let mut seen = HashSet::new();
    let mut groups = Vec::new();
    let mut total = 0usize;

    for (source, raw_candidates) in fields {
        if total >= MAX_LINKS_PER_EVENT {
            break;
        }
        let mut accepted = Vec::new();
        for raw in raw_candidates {
            if total >= MAX_LINKS_PER_EVENT {
                break;
            }
            if let Some(candidate) = accept_candidate(&raw, source == CalendarLinkSource::EventUrl) {
                if seen.insert(candidate.clone()) {
                    accepted.push(candidate);
                    total += 1;
                }
            }
        }
        if !accepted.is_empty() {
            groups.push(CalendarLinkGroup {
                source,
                links: accepted,
            });
        }
    }

    groups
}

pub fn extract_calendar_links(
    url: Option<&str>,
    location: Option<&str>,
    notes: Option<&str>,
    title: Option<&str>,
) -> Vec<Url> {
    extract_calendar_link_groups(url, location, notes, title)
        .into_iter()
        .flat_map(|g| g.links)
        .collect()
}

fn scan_urls(field: Option<&str>) -> Vec<String> {
    let Some(text) = field else {
        return Vec::new();
    };
    let capped = if text.len() > MAX_FIELD_BYTES {
        let mut end = MAX_FIELD_BYTES;
        while !text.is_char_boundary(end) && end > 0 {
            end -= 1;
        }
        &text[..end]
    } else {
        text
    };

    let mut out = Vec::new();
    let bytes = capped.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        let rest = &capped[i..];
        let matched = (rest.len() >= 8 && rest.as_bytes()[..8].eq_ignore_ascii_case(b"https://"))
            || (rest.len() >= 18
                && rest.as_bytes()[..18].eq_ignore_ascii_case(b"conferenceguest://"));
        if matched {
            let mut end = i;
            while end < bytes.len() {
                let b = bytes[end];
                if b.is_ascii_whitespace() || matches!(b, b'<' | b'>' | b'"' | b'\'') {
                    break;
                }
                end += 1;
            }
            let raw = trim_trailing_url_punctuation(&capped[i..end]);
            if !raw.is_empty() {
                out.push(raw.to_string());
            }
            i = end;
        } else {
            i += capped[i..]
                .chars()
                .next()
                .map(|c| c.len_utf8())
                .unwrap_or(1);
        }
    }
    out
}

fn trim_trailing_url_punctuation(mut s: &str) -> &str {
    loop {
        let trimmed = s.trim_end_matches(|c: char| matches!(c, '.' | ',' | ';' | ':' | '!' | '?' | ']' | '}' | '>'));
        let trimmed = if trimmed.ends_with(')') {
            let opens = trimmed.matches('(').count();
            let closes = trimmed.matches(')').count();
            if closes > opens {
                &trimmed[..trimmed.len() - 1]
            } else {
                trimmed
            }
        } else {
            trimmed
        };
        if trimmed.len() == s.len() {
            return trimmed;
        }
        s = trimmed;
    }
}

fn is_static_asset_url(url: &Url) -> bool {
    let Some(last) = url
        .path_segments()
        .and_then(|segs| segs.filter(|s| !s.is_empty()).last())
    else {
        return false;
    };
    let Some((_, ext)) = last.rsplit_once('.') else {
        return false;
    };
    let lower = ext.to_ascii_lowercase();
    IGNORED_STATIC_EXTENSIONS.contains(&lower.as_str())
}

fn accept_candidate(raw: &str, is_event_url: bool) -> Option<Url> {
    let clean = raw.trim();
    if clean.is_empty() {
        return None;
    }
    if let Ok(tm) = TelemostTarget::parse(clean) {
        return Some(tm.invitation_url);
    }
    if let Ok(tc) = TrueConfTarget::parse(clean) {
        return Some(tc.invitation_url);
    }
    if let Ok(target) = JoinTarget::parse(clean, None) {
        if is_static_asset_url(&target.invitation_url) {
            return None;
        }
        return Some(target.invitation_url);
    }
    if is_event_url {
        if let Ok(parsed) = Url::parse(clean) {
            if parsed.scheme().eq_ignore_ascii_case("https")
                && parsed.host_str().is_some_and(|h| !h.is_empty())
                && parsed.username().is_empty()
                && parsed.password().is_none()
                && !is_static_asset_url(&parsed)
            {
                return Some(parsed);
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extracts_unseen_jitsi_and_other_https_links_agnostically() {
        let groups = extract_calendar_link_groups(
            None,
            Some("Join: https://jitsi.speechpro.com/DK5."),
            Some(
                "Slides: https://files.example.org/deck.pdf\n\
                 Insecure: http://plain.example.org/room\n\
                 Bare: https://bare.example.org/\n\
                 Subpath: (https://kachat.app/jitsi/test)\n\
                 Doc: https://docs.example.org/agenda/q4",
            ),
            Some("Weekly Planning Sync"),
        );
        assert_eq!(groups.len(), 2);
        assert_eq!(groups[0].source, CalendarLinkSource::Location);
        assert_eq!(
            groups[0].links.iter().map(|u| u.as_str()).collect::<Vec<_>>(),
            vec!["https://jitsi.speechpro.com/DK5"]
        );
        assert_eq!(groups[1].source, CalendarLinkSource::Notes);
        assert_eq!(
            groups[1].links.iter().map(|u| u.as_str()).collect::<Vec<_>>(),
            vec![
                "https://kachat.app/jitsi/test",
                "https://docs.example.org/agenda/q4"
            ]
        );
    }

    #[test]
    fn rejects_plain_text_and_handles_handoff_deep_links() {
        assert!(extract_calendar_links(
            None,
            Some("Board Room, Building 2"),
            Some("Bring laptop and notes"),
            Some("Standup")
        )
        .is_empty());

        let links = extract_calendar_links(
            None,
            None,
            Some("Open conferenceguest://join?url=https%3A%2F%2Fkachat.app%2Fjitsi%2Ftest"),
            None,
        );
        assert_eq!(
            links.iter().map(|u| u.as_str()).collect::<Vec<_>>(),
            vec!["https://kachat.app/jitsi/test"]
        );
    }
}
