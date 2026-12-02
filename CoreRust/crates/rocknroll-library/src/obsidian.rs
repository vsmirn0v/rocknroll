use crate::store::LibraryError;
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ExportMode {
    MeetingFile,
    Worklog,
    MeetingFilePlusIndex,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ObsidianConflict {
    pub relative_path: String,
    pub expected_block_sha256: String,
    pub actual_block_sha256: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ObsidianExportResult {
    pub written_path: PathBuf,
    pub block_sha256: String,
    pub file_sha256: String,
    pub backup_path: Option<PathBuf>,
}

pub struct ObsidianExporter {
    vault_root: PathBuf,
    backup_root: PathBuf,
}

impl ObsidianExporter {
    pub fn new(vault_root: impl Into<PathBuf>, backup_root: impl Into<PathBuf>) -> Self {
        Self {
            vault_root: vault_root.into(),
            backup_root: backup_root.into(),
        }
    }

    pub fn managed_markers(session_id: &str) -> (String, String) {
        (
            format!("<!-- rocknroll:begin:{session_id} -->"),
            format!("<!-- rocknroll:end:{session_id} -->"),
        )
    }

    pub fn render_session_block(
        session_id: &str,
        title: &str,
        started_at: DateTime<Utc>,
        notes_markdown: &str,
        outcome_summary: Option<&str>,
    ) -> String {
        let (begin, end) = Self::managed_markers(session_id);
        let mut out = String::new();
        out.push_str(&begin);
        out.push('\n');
        out.push_str(&format!("## {title}\n"));
        out.push_str(&format!("- Date: {}\n\n", started_at.to_rfc3339()));
        out.push_str("### Notes\n\n");
        if notes_markdown.trim().is_empty() {
            out.push_str("_No personal notes recorded._\n");
        } else {
            out.push_str(notes_markdown.trim_end());
            out.push('\n');
        }
        if let Some(summary) = outcome_summary.filter(|s| !s.trim().is_empty()) {
            out.push_str("\n### Outcome\n\n");
            out.push_str(summary.trim_end());
            out.push('\n');
        }
        out.push_str(&end);
        out
    }

    /// Finds the byte range `[begin_start, end_end)` of a managed block outside fenced code blocks.
    pub fn find_managed_block_range(content: &str, session_id: &str) -> Option<(usize, usize)> {
        let (begin_marker, end_marker) = Self::managed_markers(session_id);
        let mut offset = 0usize;
        let mut in_fence = false;
        let mut begin_pos: Option<usize> = None;

        for line in content.split_inclusive('\n') {
            let trimmed = line.trim_start();
            if trimmed.starts_with("```") || trimmed.starts_with("~~~") {
                in_fence = !in_fence;
            } else if !in_fence {
                let clean = line.trim_end_matches(&['\r', '\n'][..]);
                if clean == begin_marker && begin_pos.is_none() {
                    begin_pos = Some(offset);
                } else if clean == end_marker {
                    if let Some(start) = begin_pos {
                        let end_no_nl = offset + clean.len();
                        return Some((start, end_no_nl));
                    }
                }
            }
            offset += line.len();
        }
        None
    }

    pub fn export_session(
        &self,
        relative_path: &str,
        session_id: &str,
        rendered_block: &str,
        expected_prior_block_sha256: Option<&str>,
        append_at_end: bool,
    ) -> Result<ObsidianExportResult, LibraryError> {
        let target = self.safe_vault_path(relative_path)?;
        if let Some(parent) = target.parent() {
            fs::create_dir_all(parent)?;
        }

        let existing = if target.exists() {
            Some(fs::read_to_string(&target)?)
        } else {
            None
        };

        let mut backup_path = None;
        let new_content = if let Some(ref cur) = existing {
            if let Some((start, end)) = Self::find_managed_block_range(cur, session_id) {
                let current_block = &cur[start..end];
                let current_hash = sha256_hex(current_block.as_bytes());
                if let Some(expected) = expected_prior_block_sha256 {
                    if current_hash != expected {
                        return Err(LibraryError::Conflict {
                            path: relative_path.to_string(),
                        });
                    }
                }
                backup_path = Some(self.write_backup(relative_path, cur.as_bytes())?);
                format!("{}{}{}", &cur[..start], rendered_block, &cur[end..])
            } else {
                backup_path = Some(self.write_backup(relative_path, cur.as_bytes())?);
                if append_at_end {
                    if cur.ends_with('\n') {
                        format!("{cur}\n{rendered_block}\n")
                    } else {
                        format!("{cur}\n\n{rendered_block}\n")
                    }
                } else {
                    let insert_at = Self::frontmatter_end_offset(cur);
                    format!(
                        "{}{rendered_block}\n\n{}",
                        &cur[..insert_at],
                        &cur[insert_at..]
                    )
                }
            }
        } else {
            format!("{rendered_block}\n")
        };

        atomic_write(&target, new_content.as_bytes())?;
        Ok(ObsidianExportResult {
            written_path: target,
            block_sha256: sha256_hex(rendered_block.as_bytes()),
            file_sha256: sha256_hex(new_content.as_bytes()),
            backup_path,
        })
    }

    fn frontmatter_end_offset(content: &str) -> usize {
        if !content.starts_with("---\n") && !content.starts_with("---\r\n") {
            return 0;
        }
        let mut offset = 0usize;
        for (idx, line) in content.split_inclusive('\n').enumerate() {
            offset += line.len();
            if idx > 0 && line.trim_end_matches(&['\r', '\n'][..]) == "---" {
                return offset;
            }
        }
        0
    }

    fn safe_vault_path(&self, relative_path: &str) -> Result<PathBuf, LibraryError> {
        let rel = Path::new(relative_path);
        if rel.is_absolute()
            || rel
                .components()
                .any(|c| matches!(c, std::path::Component::ParentDir))
        {
            return Err(LibraryError::Conflict {
                path: relative_path.to_string(),
            });
        }
        Ok(self.vault_root.join(rel))
    }

    fn write_backup(&self, relative_path: &str, bytes: &[u8]) -> Result<PathBuf, LibraryError> {
        let safe_name = relative_path.replace(['/', '\\', ':'], "_");
        let dir = self.backup_root.join(&safe_name);
        fs::create_dir_all(&dir)?;
        let ts = Utc::now().timestamp_nanos_opt().unwrap_or(0);
        let backup = dir.join(format!("{ts}.bak.md"));
        atomic_write(&backup, bytes)?;

        let mut entries: Vec<_> = fs::read_dir(&dir)?
            .filter_map(|e| e.ok())
            .filter(|e| e.path().is_file())
            .collect();
        entries.sort_by_key(|e| e.file_name());
        if entries.len() > 20 {
            for old in &entries[..entries.len() - 20] {
                let _ = fs::remove_file(old.path());
            }
        }
        Ok(backup)
    }
}

pub fn atomic_write(path: &Path, data: &[u8]) -> Result<(), LibraryError> {
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent)?;
    let tmp = parent.join(format!(
        ".tmp-{}-{}",
        std::process::id(),
        uuid::Uuid::new_v4()
    ));
    {
        let mut f = fs::File::create(&tmp)?;
        f.write_all(data)?;
        f.sync_all()?;
    }
    fs::rename(&tmp, path)?;
    #[cfg(unix)]
    if let Ok(dir) = fs::File::open(parent) {
        let _ = dir.sync_all();
    }
    Ok(())
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    hex::encode(Sha256::digest(bytes))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn patches_managed_block_creates_backup_and_detects_conflicts() {
        let vault = tempdir().unwrap();
        let backups = tempdir().unwrap();
        let exporter = ObsidianExporter::new(vault.path(), backups.path());

        let block1 = ObsidianExporter::render_session_block(
            "sess-1",
            "Rehearsal",
            Utc::now(),
            "- Check levels",
            None,
        );
        let res1 = exporter
            .export_session("Meetings/rehearsal.md", "sess-1", &block1, None, true)
            .unwrap();
        assert!(res1.backup_path.is_none());

        let block2 = ObsidianExporter::render_session_block(
            "sess-1",
            "Rehearsal",
            Utc::now(),
            "- Check levels\n- Record bass",
            Some("Agreed on BPM 124."),
        );
        let res2 = exporter
            .export_session(
                "Meetings/rehearsal.md",
                "sess-1",
                &block2,
                Some(&res1.block_sha256),
                true,
            )
            .unwrap();
        assert!(res2.backup_path.unwrap().exists());

        // Simulate user manually editing inside the managed block in Obsidian.
        let disk = fs::read_to_string(&res2.written_path).unwrap();
        let tampered = disk.replace("Record bass", "Record synth");
        fs::write(&res2.written_path, tampered).unwrap();

        let err = exporter
            .export_session(
                "Meetings/rehearsal.md",
                "sess-1",
                &block2,
                Some(&res2.block_sha256),
                true,
            )
            .unwrap_err();
        assert!(matches!(err, LibraryError::Conflict { .. }));
    }
}
