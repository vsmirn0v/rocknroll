use crate::targets::{MeetingEngineKind, MeetingRoomIdentity};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use std::collections::{HashMap, HashSet};
use url::Url;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RecentRoom {
    pub invitation_url: Url,
    pub title: String,
    pub alias: Option<String>,
    pub identifier: String,
    pub is_starred: bool,
    pub last_joined: DateTime<Utc>,
    pub favorite_position: Option<i64>,
    pub has_been_joined: Option<bool>,
    pub engine: Option<MeetingEngineKind>,
    pub latest_invitation_url: Option<Url>,
}

impl RecentRoom {
    pub fn id(&self) -> &str {
        self.invitation_url.as_str()
    }

    pub fn display_title(&self) -> &str {
        self.alias.as_deref().unwrap_or(&self.title)
    }

    pub fn last_visit(&self) -> Option<DateTime<Utc>> {
        if self.has_been_joined == Some(false) {
            None
        } else {
            Some(self.last_joined)
        }
    }

    pub fn join_url(&self) -> &Url {
        self.latest_invitation_url
            .as_ref()
            .unwrap_or(&self.invitation_url)
    }
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RecentRoomWire {
    #[serde(rename = "invitationURL")]
    invitation_url: Url,
    title: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    alias: Option<String>,
    identifier: String,
    is_starred: bool,
    last_joined: DateTime<Utc>,
    #[serde(skip_serializing_if = "Option::is_none")]
    favorite_position: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    has_been_joined: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    engine: Option<MeetingEngineKind>,
    #[serde(skip_serializing_if = "Option::is_none")]
    engine_identifier: Option<String>,
    #[serde(rename = "latestInvitationURL", skip_serializing_if = "Option::is_none")]
    latest_invitation_url: Option<Url>,
}

impl Serialize for RecentRoom {
    fn serialize<S: Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        let wire = RecentRoomWire {
            invitation_url: self.invitation_url.clone(),
            title: self.title.clone(),
            alias: self.alias.clone(),
            identifier: self.identifier.clone(),
            is_starred: self.is_starred,
            last_joined: self.last_joined,
            favorite_position: self.favorite_position,
            has_been_joined: self.has_been_joined,
            engine: self.engine.and_then(|e| e.persistence_hint()),
            engine_identifier: self.engine.map(|e| e.as_str().to_string()),
            latest_invitation_url: self.latest_invitation_url.clone(),
        };
        wire.serialize(serializer)
    }
}

impl<'de> Deserialize<'de> for RecentRoom {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let wire = RecentRoomWire::deserialize(deserializer)?;
        let engine = wire
            .engine_identifier
            .as_deref()
            .and_then(MeetingEngineKind::from_raw)
            .or(wire.engine);
        Ok(Self {
            invitation_url: wire.invitation_url,
            title: wire.title,
            alias: wire.alias,
            identifier: wire.identifier,
            is_starred: wire.is_starred,
            last_joined: wire.last_joined,
            favorite_position: wire.favorite_position,
            has_been_joined: wire.has_been_joined,
            engine,
            latest_invitation_url: wire.latest_invitation_url,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct RecentRooms {
    pub items: Vec<RecentRoom>,
}

impl RecentRooms {
    pub fn new(items: Vec<RecentRoom>) -> Self {
        let mut s = Self { items };
        s.normalize();
        s
    }

    pub fn record(
        &mut self,
        url: Url,
        title: &str,
        identifier: &str,
        date: DateTime<Utc>,
        engine: Option<MeetingEngineKind>,
    ) {
        let clean_title: String = title.trim().chars().take(80).collect();
        if let Some(idx) = self.matching_index(&url, engine) {
            self.items[idx].last_joined = date;
            self.items[idx].has_been_joined = Some(true);
            self.items[idx].engine = engine.or(self.items[idx].engine);
            self.items[idx].latest_invitation_url = Some(url);
            if !clean_title.is_empty() {
                self.items[idx].title = clean_title;
            }
        } else {
            self.items.push(RecentRoom {
                invitation_url: url,
                title: if clean_title.is_empty() {
                    identifier.to_string()
                } else {
                    clean_title
                },
                alias: None,
                identifier: identifier.to_string(),
                is_starred: false,
                last_joined: date,
                favorite_position: None,
                has_been_joined: Some(true),
                engine,
                latest_invitation_url: None,
            });
        }
        self.normalize();
    }

    pub fn save_favorite(
        &mut self,
        url: Url,
        title: &str,
        identifier: &str,
        engine: Option<MeetingEngineKind>,
        date: DateTime<Utc>,
    ) {
        if let Some(idx) = self.matching_index(&url, engine) {
            self.items[idx].engine = engine.or(self.items[idx].engine);
            if !self.items[idx].is_starred {
                let target_url = self.items[idx].invitation_url.clone();
                self.toggle_star(&target_url);
            }
            return;
        }
        let truncated: String = title.chars().take(80).collect();
        self.items.push(RecentRoom {
            invitation_url: url.clone(),
            title: truncated.clone(),
            alias: Some(truncated),
            identifier: identifier.to_string(),
            is_starred: false,
            last_joined: date,
            favorite_position: None,
            has_been_joined: Some(false),
            engine,
            latest_invitation_url: None,
        });
        self.toggle_star(&url);
    }

    pub fn toggle_star(&mut self, url: &Url) {
        let Some(idx) = self.items.iter().position(|r| &r.invitation_url == url) else {
            return;
        };
        let previous: Vec<String> = self
            .items
            .iter()
            .filter(|r| r.is_starred)
            .map(|r| r.id().to_string())
            .collect();
        self.items[idx].is_starred = !self.items[idx].is_starred;
        if self.items[idx].is_starred {
            let mut ordered = vec![self.items[idx].id().to_string()];
            ordered.extend(previous);
            self.assign_favorite_positions(&ordered);
        } else {
            self.items[idx].favorite_position = None;
        }
        self.normalize();
    }

    pub fn set_favorite_order(&mut self, ids: &[String]) -> bool {
        let current: Vec<String> = self
            .items
            .iter()
            .filter(|r| r.is_starred)
            .map(|r| r.id().to_string())
            .collect();
        let ordered = ordered_room_ids(ids, &current);
        if ordered == current {
            return false;
        }
        self.assign_favorite_positions(&ordered);
        self.normalize();
        true
    }

    fn assign_favorite_positions(&mut self, ids: &[String]) {
        let positions: HashMap<&str, i64> = ids
            .iter()
            .enumerate()
            .map(|(i, id)| (id.as_str(), i as i64))
            .collect();
        for item in &mut self.items {
            if item.is_starred {
                item.favorite_position = positions.get(item.id()).copied();
            }
        }
    }

    fn matching_index(&self, url: &Url, engine: Option<MeetingEngineKind>) -> Option<usize> {
        if let Some(idx) = self
            .items
            .iter()
            .position(|r| &r.invitation_url == url || r.join_url() == url)
        {
            return Some(idx);
        }
        let matches: Vec<usize> = self
            .items
            .iter()
            .enumerate()
            .filter_map(|(idx, room)| {
                let identity = MeetingRoomIdentity::from_url(url, engine.or(room.engine))?;
                let room_id = MeetingRoomIdentity::from_url(room.join_url(), room.engine.or(engine))?;
                if identity == room_id {
                    Some(idx)
                } else {
                    None
                }
            })
            .collect();
        let kinds: HashSet<MeetingEngineKind> = matches
            .iter()
            .filter_map(|&idx| {
                let r = &self.items[idx];
                MeetingRoomIdentity::from_url(r.join_url(), r.engine).map(|id| id.engine)
            })
            .collect();
        if engine.is_none() && kinds.len() > 1 {
            return None;
        }
        matches.first().copied()
    }

    fn normalize(&mut self) {
        self.items.sort_by(|a, b| {
            b.is_starred
                .cmp(&a.is_starred)
                .then_with(|| {
                    if a.is_starred {
                        match (a.favorite_position, b.favorite_position) {
                            (Some(pa), Some(pb)) => pa.cmp(&pb).then_with(|| a.id().cmp(b.id())),
                            (Some(_), None) => std::cmp::Ordering::Less,
                            (None, Some(_)) => std::cmp::Ordering::Greater,
                            (None, None) => std::cmp::Ordering::Equal,
                        }
                    } else {
                        std::cmp::Ordering::Equal
                    }
                })
                .then_with(|| b.last_joined.cmp(&a.last_joined))
                .then_with(|| a.id().cmp(b.id()))
        });

        if self
            .items
            .iter()
            .any(|r| r.is_starred && r.favorite_position.is_none())
        {
            let ids: Vec<String> = self
                .items
                .iter()
                .filter(|r| r.is_starred)
                .map(|r| r.id().to_string())
                .collect();
            self.assign_favorite_positions(&ids);
        }

        let mut unstarred = 0usize;
        self.items.retain(|room| {
            if room.is_starred {
                return true;
            }
            if room.last_visit().is_none() {
                return false;
            }
            unstarred += 1;
            unstarred <= 10
        });
    }
}

fn ordered_room_ids(requested: &[String], current: &[String]) -> Vec<String> {
    let allowed: HashSet<&str> = current.iter().map(|s| s.as_str()).collect();
    let mut seen: HashSet<&str> = HashSet::new();
    let mut out = Vec::new();
    for id in requested.iter().chain(current.iter()) {
        if allowed.contains(id.as_str()) && seen.insert(id.as_str()) {
            out.push(id.clone());
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::Duration;

    #[test]
    fn keeps_starred_rooms_and_caps_recent_at_ten() {
        let mut rooms = RecentRooms::default();
        let t0 = Utc::now();
        for i in 0..15 {
            let u = Url::parse(&format!("https://meet.example.com/r{i}")).unwrap();
            rooms.record(u, &format!("Room {i}"), &format!("r{i}"), t0 + Duration::seconds(i), None);
        }
        assert_eq!(rooms.items.len(), 10);
        let fav = Url::parse("https://rock.glowsoft.ru/jams/test").unwrap();
        rooms.save_favorite(fav.clone(), "Test Jam", "test", Some(MeetingEngineKind::Community), t0);
        assert_eq!(rooms.items.len(), 11);
        assert!(rooms.items[0].is_starred);
        assert_eq!(rooms.items[0].last_visit(), None);
    }
}
