use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct SyncVersion {
    pub lamport: u64,
    pub updated_at_ms: i64,
    pub device_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NoteMergeResult {
    pub markdown: String,
    pub had_conflict: bool,
    pub archived_loser: Option<String>,
}

pub struct NoteThreeWayMerger;

impl NoteThreeWayMerger {
    pub fn merge(
        base: Option<&str>,
        local: &str,
        local_version: &SyncVersion,
        remote: &str,
        remote_version: &SyncVersion,
    ) -> NoteMergeResult {
        if local == remote {
            return NoteMergeResult {
                markdown: local.to_string(),
                had_conflict: false,
                archived_loser: None,
            };
        }

        let local_trimmed = local.trim();
        let remote_trimmed = remote.trim();
        let base_trimmed = base.map(|b| b.trim()).unwrap_or("");

        if let Some(b) = base {
            if local == b {
                return NoteMergeResult {
                    markdown: remote.to_string(),
                    had_conflict: false,
                    archived_loser: None,
                };
            }
            if remote == b {
                return NoteMergeResult {
                    markdown: local.to_string(),
                    had_conflict: false,
                    archived_loser: None,
                };
            }
        }

        if base.is_none() || base_trimmed.is_empty() {
            if local_trimmed.is_empty() {
                return NoteMergeResult {
                    markdown: remote.to_string(),
                    had_conflict: false,
                    archived_loser: None,
                };
            }
            if remote_trimmed.is_empty() {
                return NoteMergeResult {
                    markdown: local.to_string(),
                    had_conflict: false,
                    archived_loser: None,
                };
            }
            let (first, second) = if local_version < remote_version {
                (local, remote)
            } else {
                (remote, local)
            };
            return NoteMergeResult {
                markdown: Self::merge_fresh_notes(first, second),
                had_conflict: false,
                archived_loser: None,
            };
        }

        let base_lines = Self::lines(base.unwrap_or(""));
        let local_lines = Self::lines(local);
        let remote_lines = Self::lines(remote);

        let local_map: HashMap<usize, usize> =
            Self::lcs_matches(&base_lines, &local_lines).into_iter().collect();
        let remote_map: HashMap<usize, usize> =
            Self::lcs_matches(&base_lines, &remote_lines).into_iter().collect();

        let mut anchors: Vec<(usize, usize, usize)> = Vec::new();
        let mut last_local: isize = -1;
        let mut last_remote: isize = -1;
        for b in 0..base_lines.len() {
            if let (Some(&li), Some(&ri)) = (local_map.get(&b), remote_map.get(&b)) {
                if li as isize > last_local && ri as isize > last_remote {
                    anchors.push((b, li, ri));
                    last_local = li as isize;
                    last_remote = ri as isize;
                }
            }
        }
        anchors.push((base_lines.len(), local_lines.len(), remote_lines.len()));

        let mut output: Vec<String> = Vec::new();
        let mut had_conflict = false;
        let mut base_cursor = 0usize;
        let mut local_cursor = 0usize;
        let mut remote_cursor = 0usize;

        for (b_end, l_end, r_end) in anchors {
            let b_slice = &base_lines[base_cursor..b_end];
            let l_slice = &local_lines[local_cursor..l_end];
            let r_slice = &remote_lines[remote_cursor..r_end];

            if !(b_slice.is_empty() && l_slice.is_empty() && r_slice.is_empty()) {
                if l_slice == r_slice {
                    output.extend_from_slice(l_slice);
                } else if l_slice == b_slice {
                    output.extend_from_slice(r_slice);
                } else if r_slice == b_slice {
                    output.extend_from_slice(l_slice);
                } else if b_slice.is_empty() {
                    let (first, second) = if local_version < remote_version {
                        (l_slice, r_slice)
                    } else {
                        (r_slice, l_slice)
                    };
                    output.extend(Self::merge_disjoint_additions(first, second));
                } else {
                    had_conflict = true;
                    let remote_wins = local_version < remote_version;
                    let (primary, secondary) = if remote_wins {
                        (r_slice, l_slice)
                    } else {
                        (l_slice, r_slice)
                    };
                    output.extend_from_slice(primary);
                    if !secondary.is_empty() {
                        output.push("> Note from another device:".to_string());
                        for line in secondary {
                            if line.is_empty() {
                                output.push(">".to_string());
                            } else {
                                output.push(format!("> {line}"));
                            }
                        }
                    }
                }
            }

            if b_end < base_lines.len() {
                output.push(base_lines[b_end].clone());
            }
            base_cursor = b_end + 1;
            local_cursor = l_end + 1;
            remote_cursor = r_end + 1;
        }

        let merged = output.join("\n");
        let archived_loser = if had_conflict {
            Some(if local_version < remote_version {
                local.to_string()
            } else {
                remote.to_string()
            })
        } else {
            None
        };

        NoteMergeResult {
            markdown: merged,
            had_conflict,
            archived_loser,
        }
    }

    fn merge_disjoint_additions(first: &[String], second: &[String]) -> Vec<String> {
        if first == second {
            return first.to_vec();
        }
        if first.is_empty() {
            return second.to_vec();
        }
        if second.is_empty() {
            return first.to_vec();
        }
        let matches = Self::lcs_matches(first, second);
        let mut out = Vec::new();
        let mut cursor_a = 0usize;
        let mut cursor_b = 0usize;
        for (idx_a, idx_b) in matches {
            out.extend_from_slice(&first[cursor_a..idx_a]);
            out.extend_from_slice(&second[cursor_b..idx_b]);
            out.push(first[idx_a].clone());
            cursor_a = idx_a + 1;
            cursor_b = idx_b + 1;
        }
        out.extend_from_slice(&first[cursor_a..]);
        out.extend_from_slice(&second[cursor_b..]);
        out
    }

    fn merge_fresh_notes(first: &str, second: &str) -> String {
        let first_paras: Vec<String> = first
            .split("\n\n")
            .map(|p| p.trim().to_string())
            .filter(|p| !p.is_empty())
            .collect();
        let second_paras: Vec<String> = second
            .split("\n\n")
            .map(|p| p.trim().to_string())
            .filter(|p| !p.is_empty())
            .collect();
        let mut seen: HashSet<String> = first_paras.iter().cloned().collect();
        let mut combined = first_paras;
        for p in second_paras {
            if seen.insert(p.clone()) {
                combined.push(p);
            }
        }
        combined.join("\n\n")
    }

    fn lines(text: &str) -> Vec<String> {
        text.replace("\r\n", "\n")
            .split('\n')
            .map(|s| s.to_string())
            .collect()
    }

    fn lcs_matches(base: &[String], target: &[String]) -> Vec<(usize, usize)> {
        let mut prefix = 0usize;
        while prefix < base.len() && prefix < target.len() && base[prefix] == target[prefix] {
            prefix += 1;
        }
        let mut suffix = 0usize;
        while prefix + suffix < base.len()
            && prefix + suffix < target.len()
            && base[base.len() - 1 - suffix] == target[target.len() - 1 - suffix]
        {
            suffix += 1;
        }

        let mut result = Vec::with_capacity(prefix + suffix + 16);
        for i in 0..prefix {
            result.push((i, i));
        }

        let b_start = prefix;
        let b_end = base.len() - suffix;
        let t_start = prefix;
        let t_end = target.len() - suffix;
        let m = b_end - b_start;
        let n = t_end - t_start;

        if m > 0 && n > 0 {
            if m * n <= 200_000 {
                let mut dp = vec![vec![0usize; n + 1]; m + 1];
                for i in (0..m).rev() {
                    for j in (0..n).rev() {
                        if base[b_start + i] == target[t_start + j] {
                            dp[i][j] = dp[i + 1][j + 1] + 1;
                        } else {
                            dp[i][j] = dp[i + 1][j].max(dp[i][j + 1]);
                        }
                    }
                }
                let mut i = 0usize;
                let mut j = 0usize;
                while i < m && j < n {
                    if base[b_start + i] == target[t_start + j] {
                        result.push((b_start + i, t_start + j));
                        i += 1;
                        j += 1;
                    } else if dp[i + 1][j] >= dp[i][j + 1] {
                        i += 1;
                    } else {
                        j += 1;
                    }
                }
            } else {
                let mut target_indices: HashMap<&str, Vec<usize>> = HashMap::new();
                for j in 0..n {
                    target_indices
                        .entry(target[t_start + j].as_str())
                        .or_default()
                        .push(j);
                }
                let mut last_j: isize = -1;
                for i in 0..m {
                    if let Some(matches) = target_indices.get(base[b_start + i].as_str()) {
                        if let Some(&next_j) = matches.iter().find(|&&j| j as isize > last_j) {
                            result.push((b_start + i, t_start + next_j));
                            last_j = next_j as isize;
                        }
                    }
                }
            }
        }

        for s in 0..suffix {
            result.push((base.len() - suffix + s, target.len() - suffix + s));
        }
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ver(lamport: u64, dev: &str) -> SyncVersion {
        SyncVersion {
            lamport,
            updated_at_ms: lamport as i64 * 1000,
            device_id: dev.to_string(),
        }
    }

    #[test]
    fn merges_disjoint_edits_cleanly_and_marks_same_line_conflicts() {
        let base = "Header\nLine A\nFooter";
        let local = "Header edited\nLine A\nFooter";
        let remote = "Header\nLine A\nFooter edited";
        let clean = NoteThreeWayMerger::merge(
            Some(base),
            local,
            &ver(1, "mac"),
            remote,
            &ver(2, "win"),
        );
        assert!(!clean.had_conflict);
        assert_eq!(clean.markdown, "Header edited\nLine A\nFooter edited");

        let conflict = NoteThreeWayMerger::merge(
            Some("Topic"),
            "Topic: A",
            &ver(1, "mac"),
            "Topic: B",
            &ver(2, "win"),
        );
        assert!(conflict.had_conflict);
        assert!(conflict.markdown.contains("Topic: B"));
        assert!(conflict.markdown.contains("> Note from another device:\n> Topic: A"));
        assert_eq!(conflict.archived_loser.as_deref(), Some("Topic: A"));
    }
}
