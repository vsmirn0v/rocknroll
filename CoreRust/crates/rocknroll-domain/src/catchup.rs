use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeSet, HashMap, HashSet};
use uuid::Uuid;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MissedReason {
    AnotherCall,
    Connection,
    AudioInterruption,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MissedInterval {
    pub id: Uuid,
    pub start: DateTime<Utc>,
    pub end: Option<DateTime<Utc>>,
    pub reasons: BTreeSet<MissedReason>,
}

impl MissedInterval {
    pub fn is_ongoing(&self) -> bool {
        self.end.is_none()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TranscriptSegment {
    pub id: String,
    pub speaker: Option<String>,
    pub is_own: Option<bool>,
    pub speaker_role: Option<String>,
    pub text: String,
    pub spoken_at: Option<DateTime<Utc>>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CatchUpTimeline {
    pub intervals: Vec<MissedInterval>,
    pub segments: Vec<TranscriptSegment>,
    pub is_truncated: bool,
    pub last_reviewed_count: usize,
    pub reviewed_interval_ids: HashSet<Uuid>,
    active_reasons: HashSet<MissedReason>,
    #[serde(skip)]
    segments_by_id: HashMap<String, usize>,
}

impl CatchUpTimeline {
    pub fn unread_count(&self) -> usize {
        self.intervals
            .iter()
            .filter(|i| !self.reviewed_interval_ids.contains(&i.id))
            .count()
    }

    pub fn mark_reviewed(&mut self) {
        for interval in &self.intervals {
            self.reviewed_interval_ids.insert(interval.id);
        }
        self.last_reviewed_count = self.intervals.len();
    }

    pub fn begin(&mut self, reason: MissedReason, at: DateTime<Utc>) {
        if !self.active_reasons.insert(reason) {
            return;
        }
        if self.active_reasons.len() == 1 {
            let mut reasons = BTreeSet::new();
            reasons.insert(reason);
            self.intervals.push(MissedInterval {
                id: Uuid::new_v4(),
                start: at,
                end: None,
                reasons,
            });
            if self.intervals.len() > 100 {
                let removed = self.intervals.remove(0);
                self.reviewed_interval_ids.remove(&removed.id);
                self.is_truncated = true;
            }
        } else if let Some(last) = self.intervals.last_mut() {
            if last.end.is_none() {
                last.reasons.insert(reason);
            }
        }
    }

    pub fn end(&mut self, reason: MissedReason, at: DateTime<Utc>) {
        if !self.active_reasons.remove(&reason) || !self.active_reasons.is_empty() {
            return;
        }
        if let Some(last) = self.intervals.last_mut() {
            if last.end.is_none() {
                last.end = Some(if at > last.start { at } else { last.start });
            }
        }
    }

    pub fn upsert_segment(&mut self, segment: TranscriptSegment) {
        if self.segments_by_id.is_empty() && !self.segments.is_empty() {
            for (idx, seg) in self.segments.iter().enumerate() {
                self.segments_by_id.insert(seg.id.clone(), idx);
            }
        }
        if let Some(&idx) = self.segments_by_id.get(&segment.id) {
            self.segments[idx] = segment;
            return;
        }
        self.segments.push(segment);
        self.segments.sort_by(|a, b| match (a.spoken_at, b.spoken_at) {
            (Some(x), Some(y)) => x.cmp(&y).then_with(|| a.id.cmp(&b.id)),
            (None, Some(_)) => std::cmp::Ordering::Greater,
            (Some(_), None) => std::cmp::Ordering::Less,
            (None, None) => a.id.cmp(&b.id),
        });
        if self.segments.len() > 5_000 {
            self.segments.remove(0);
            self.is_truncated = true;
        }
        self.segments_by_id.clear();
        for (idx, seg) in self.segments.iter().enumerate() {
            self.segments_by_id.insert(seg.id.clone(), idx);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::Duration;

    #[test]
    fn merges_overlapping_missed_reasons_and_caps_intervals() {
        let mut tl = CatchUpTimeline::default();
        let t0 = Utc::now();
        tl.begin(MissedReason::Connection, t0);
        tl.begin(MissedReason::AudioInterruption, t0 + Duration::seconds(2));
        assert_eq!(tl.intervals.len(), 1);
        assert!(tl.intervals[0].is_ongoing());
        assert_eq!(tl.intervals[0].reasons.len(), 2);

        tl.end(MissedReason::Connection, t0 + Duration::seconds(5));
        assert!(tl.intervals[0].is_ongoing());
        tl.end(MissedReason::AudioInterruption, t0 + Duration::seconds(8));
        assert!(!tl.intervals[0].is_ongoing());
        assert_eq!(tl.unread_count(), 1);
        tl.mark_reviewed();
        assert_eq!(tl.unread_count(), 0);
    }
}
