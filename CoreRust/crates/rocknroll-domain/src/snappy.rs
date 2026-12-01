use std::collections::{HashSet, VecDeque};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RosterParticipantInput {
    pub id: String,
    pub name: String,
    pub is_local: bool,
    pub speaking: bool,
    pub has_video: bool,
    pub is_sharing: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ViewportSubscriptionPlan {
    pub subscribed_camera_ids: Vec<String>,
    pub subscribed_share_ids: Vec<String>,
}

/// Caches sorted participant ID order so active-speaker churn never triggers
/// full O(N log N) sorting or UI list resets (`ef9e2322` parity).
#[derive(Debug, Default)]
pub struct RosterOrderCache {
    cached_keys: Vec<(String, String, bool)>,
    cached_ids: Vec<String>,
}

impl RosterOrderCache {
    pub fn new() -> Self {
        Self::default()
    }

    /// Returns ordered participant IDs without re-sorting when only `speaking`,
    /// `has_video`, or `is_sharing` flags change.
    pub fn order(&mut self, participants: &[RosterParticipantInput]) -> Vec<String> {
        let keys: Vec<(String, String, bool)> = participants
            .iter()
            .map(|p| (p.id.clone(), p.name.clone(), p.is_local))
            .collect();

        if keys != self.cached_keys {
            let mut indices: Vec<usize> = (0..participants.len()).collect();
            indices.sort_by(|&a, &b| {
                let pa = &participants[a];
                let pb = &participants[b];
                // Local participant first, then case-insensitive display name, then ID.
                pb.is_local
                    .cmp(&pa.is_local)
                    .then_with(|| {
                        pa.name
                            .to_lowercase()
                            .cmp(&pb.name.to_lowercase())
                    })
                    .then_with(|| pa.id.cmp(&pb.id))
            });
            self.cached_keys = keys;
            self.cached_ids = indices
                .into_iter()
                .map(|idx| participants[idx].id.clone())
                .collect();
        }

        self.cached_ids.clone()
    }
}

/// Limits subscribed remote video tracks to visible gallery page slots plus any
/// focused camera/share presenters (`13631980` parity).
pub fn compute_viewport_subscriptions(
    ordered_ids: &[String],
    page_start: usize,
    page_size: usize,
    focused_share_id: Option<&str>,
    focused_camera_id: Option<&str>,
    sharing_ids: &[String],
) -> ViewportSubscriptionPlan {
    let mut cam_seen = HashSet::new();
    let mut cameras = Vec::new();

    if let Some(focused) = focused_camera_id.filter(|s| !s.is_empty()) {
        if cam_seen.insert(focused.to_string()) {
            cameras.push(focused.to_string());
        }
    }

    if page_size > 0 && page_start < ordered_ids.len() {
        let end = page_start.saturating_add(page_size).min(ordered_ids.len());
        for id in &ordered_ids[page_start..end] {
            if cam_seen.insert(id.clone()) {
                cameras.push(id.clone());
            }
        }
    }

    let share_set: HashSet<&str> = sharing_ids.iter().map(|s| s.as_str()).collect();
    let mut share_seen = HashSet::new();
    let mut shares = Vec::new();
    if let Some(focused_share) = focused_share_id.filter(|s| !s.is_empty()) {
        if share_set.contains(focused_share) && share_seen.insert(focused_share.to_string()) {
            shares.push(focused_share.to_string());
        }
    }
    for s in sharing_ids {
        if !s.is_empty() && share_seen.insert(s.clone()) && shares.len() < 2 {
            shares.push(s.clone());
        }
    }

    ViewportSubscriptionPlan {
        subscribed_camera_ids: cameras,
        subscribed_share_ids: shares,
    }
}

/// Bounded in-memory diagnostic log buffer preventing unbounded disk writes
/// during long calls or transport chatter (`7c73e638` parity).
#[derive(Debug)]
pub struct DiagnosticRingBuffer {
    max_entries: usize,
    entries: VecDeque<String>,
    dropped_count: u64,
}

impl DiagnosticRingBuffer {
    pub fn new(max_entries: usize) -> Self {
        let cap = max_entries.max(1);
        Self {
            max_entries: cap,
            entries: VecDeque::with_capacity(cap),
            dropped_count: 0,
        }
    }

    pub fn push(&mut self, entry: impl Into<String>) {
        if self.entries.len() == self.max_entries {
            self.entries.pop_front();
            self.dropped_count += 1;
        }
        self.entries.push_back(entry.into());
    }

    pub fn snapshot(&self) -> Vec<String> {
        self.entries.iter().cloned().collect()
    }

    pub fn dropped_count(&self) -> u64 {
        self.dropped_count
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roster_cache_ignores_speaking_flips_and_reorders_on_membership_change() {
        let mut cache = RosterOrderCache::new();
        let mut list = vec![
            RosterParticipantInput {
                id: "p2".into(),
                name: "Boris".into(),
                is_local: false,
                speaking: false,
                has_video: true,
                is_sharing: false,
            },
            RosterParticipantInput {
                id: "local".into(),
                name: "Vlad".into(),
                is_local: true,
                speaking: false,
                has_video: false,
                is_sharing: false,
            },
            RosterParticipantInput {
                id: "p1".into(),
                name: "alice".into(),
                is_local: false,
                speaking: true,
                has_video: true,
                is_sharing: false,
            },
        ];

        let ordered1 = cache.order(&list);
        assert_eq!(ordered1, vec!["local", "p1", "p2"]);

        // Flip speaking flags without changing (id, name, is_local): order remains cached.
        list[0].speaking = true;
        list[2].speaking = false;
        let ordered2 = cache.order(&list);
        assert_eq!(ordered2, vec!["local", "p1", "p2"]);

        // Rename p2 -> Aaron triggers resort cleanly.
        list[0].name = "Aaron".into();
        let ordered3 = cache.order(&list);
        assert_eq!(ordered3, vec!["local", "p2", "p1"]);
    }

    #[test]
    fn viewport_subscription_limits_cameras_to_visible_page_and_focused() {
        let ids: Vec<String> = (0..12).map(|i| format!("p{i}")).collect();
        let plan = compute_viewport_subscriptions(
            &ids,
            4,
            4,
            Some("p11"),
            Some("p1"),
            &["p9".into(), "p11".into(), "p3".into()],
        );
        assert_eq!(
            plan.subscribed_camera_ids,
            vec!["p1", "p4", "p5", "p6", "p7"]
        );
        assert_eq!(plan.subscribed_share_ids, vec!["p11", "p9"]);
    }

    #[test]
    fn diagnostic_ring_buffer_bounds_entries_and_counts_drops() {
        let mut ring = DiagnosticRingBuffer::new(3);
        for i in 0..5 {
            ring.push(format!("ev-{i}"));
        }
        assert_eq!(ring.snapshot(), vec!["ev-2", "ev-3", "ev-4"]);
        assert_eq!(ring.dropped_count(), 2);
    }
}
