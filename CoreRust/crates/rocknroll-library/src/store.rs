use crate::normalization::{chunks, folded, sql_like_escaped};
use crate::schema::{CURRENT_VERSION, DDL};
use chrono::Utc;
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::path::Path;
use thiserror::Error;
use uuid::Uuid;

#[derive(Debug, Error)]
pub enum LibraryError {
    #[error("SQLite error: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("JSON error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("Conflict detected on {path}")]
    Conflict { path: String },
    #[error("Not found: {0}")]
    NotFound(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MeetingSessionRecord {
    pub session_id: String,
    pub title: String,
    pub invitation: Option<String>,
    pub room_identity: Option<String>,
    pub calendar_series_id: Option<String>,
    pub continuation_id: Option<String>,
    pub started_at: i64,
    pub ended_at: Option<i64>,
    pub time_zone_id: String,
    pub state: String,
    pub export_revision: i64,
    pub created_at: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MeetingNoteRecord {
    pub note_id: String,
    pub session_id: String,
    pub markdown: String,
    pub revision: i64,
    pub created_at: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MeetingOutcomeRecord {
    pub outcome_id: String,
    pub session_id: String,
    pub state: String,
    pub payload_json: String,
    pub revision: i64,
    pub generation_owner: Option<String>,
    pub error_code: Option<String>,
    pub created_at: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MeetingTaskRecord {
    pub task_id: String,
    pub outcome_id: String,
    pub ordinal: i64,
    pub payload_json: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExportOutboxItem {
    pub destination_id: String,
    pub session_id: String,
    pub desired_revision: i64,
    pub desired_config_revision: i64,
    pub attempt_count: i64,
    pub next_attempt_at: i64,
    pub paused: bool,
    pub last_error_code: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SearchKind {
    Meeting,
    Outcome,
    Task,
    Note,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SearchHit {
    pub kind: SearchKind,
    pub id: String,
    pub session_id: String,
    pub title: String,
    pub snippet: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MeetingHistorySummary {
    pub session_id: String,
    pub title: String,
    pub invitation: Option<String>,
    pub started_at: i64,
    pub ended_at: Option<i64>,
    pub state: String,
    pub note_preview: String,
    pub note_revision: i64,
}

pub struct MeetingLibraryStore {
    conn: Connection,
}

impl MeetingLibraryStore {
    pub fn open(db_path: &Path) -> Result<Self, LibraryError> {
        if let Some(parent) = db_path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let conn = Connection::open(db_path)?;
        Self::configure_connection(&conn)?;
        Self::migrate(&conn)?;
        Ok(Self { conn })
    }

    pub fn open_in_memory() -> Result<Self, LibraryError> {
        let conn = Connection::open_in_memory()?;
        Self::configure_connection(&conn)?;
        Self::migrate(&conn)?;
        Ok(Self { conn })
    }

    fn configure_connection(conn: &Connection) -> Result<(), LibraryError> {
        conn.execute_batch(
            "PRAGMA journal_mode = WAL;
             PRAGMA synchronous = FULL;
             PRAGMA foreign_keys = ON;
             PRAGMA busy_timeout = 5000;",
        )?;
        Ok(())
    }

    fn migrate(conn: &Connection) -> Result<(), LibraryError> {
        for stmt in DDL {
            conn.execute_batch(stmt)?;
        }
        let now = Utc::now().timestamp();
        conn.execute(
            "INSERT OR IGNORE INTO schema_migrations(version, applied_at) VALUES(?1, ?2)",
            params![CURRENT_VERSION, now],
        )?;
        Ok(())
    }

    pub fn schema_version(&self) -> Result<i64, LibraryError> {
        let v: Option<i64> = self
            .conn
            .query_row("SELECT MAX(version) FROM schema_migrations", [], |r| r.get(0))?;
        Ok(v.unwrap_or(0))
    }

    pub fn upsert_session(&mut self, session: &MeetingSessionRecord) -> Result<(), LibraryError> {
        self.conn.execute(
            "INSERT INTO meeting_sessions (
                session_id, title, title_folded, invitation, room_identity,
                calendar_series_id, continuation_id, started_at, ended_at,
                time_zone_id, state, export_revision, created_at, updated_at
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)
            ON CONFLICT(session_id) DO UPDATE SET
                title = excluded.title,
                title_folded = excluded.title_folded,
                invitation = excluded.invitation,
                room_identity = excluded.room_identity,
                calendar_series_id = excluded.calendar_series_id,
                continuation_id = excluded.continuation_id,
                ended_at = excluded.ended_at,
                time_zone_id = excluded.time_zone_id,
                state = excluded.state,
                export_revision = meeting_sessions.export_revision + 1,
                updated_at = excluded.updated_at",
            params![
                session.session_id,
                session.title,
                folded(&session.title),
                session.invitation,
                session.room_identity,
                session.calendar_series_id,
                session.continuation_id,
                session.started_at,
                session.ended_at,
                session.time_zone_id,
                session.state,
                session.export_revision,
                session.created_at,
                session.updated_at,
            ],
        )?;
        Ok(())
    }

    pub fn get_session(&self, session_id: &str) -> Result<Option<MeetingSessionRecord>, LibraryError> {
        self.conn
            .query_row(
                "SELECT session_id, title, invitation, room_identity, calendar_series_id,
                        continuation_id, started_at, ended_at, time_zone_id, state,
                        export_revision, created_at, updated_at
                 FROM meeting_sessions WHERE session_id = ?1",
                params![session_id],
                |row| {
                    Ok(MeetingSessionRecord {
                        session_id: row.get(0)?,
                        title: row.get(1)?,
                        invitation: row.get(2)?,
                        room_identity: row.get(3)?,
                        calendar_series_id: row.get(4)?,
                        continuation_id: row.get(5)?,
                        started_at: row.get(6)?,
                        ended_at: row.get(7)?,
                        time_zone_id: row.get(8)?,
                        state: row.get(9)?,
                        export_revision: row.get(10)?,
                        created_at: row.get(11)?,
                        updated_at: row.get(12)?,
                    })
                },
            )
            .optional()
            .map_err(Into::into)
    }

    pub fn list_sessions(&self, limit: usize) -> Result<Vec<MeetingSessionRecord>, LibraryError> {
        let mut stmt = self.conn.prepare(
            "SELECT session_id, title, invitation, room_identity, calendar_series_id,
                    continuation_id, started_at, ended_at, time_zone_id, state,
                    export_revision, created_at, updated_at
             FROM meeting_sessions
             ORDER BY started_at DESC, session_id ASC
             LIMIT ?1",
        )?;
        let rows = stmt.query_map(params![limit as i64], |row| {
            Ok(MeetingSessionRecord {
                session_id: row.get(0)?,
                title: row.get(1)?,
                invitation: row.get(2)?,
                room_identity: row.get(3)?,
                calendar_series_id: row.get(4)?,
                continuation_id: row.get(5)?,
                started_at: row.get(6)?,
                ended_at: row.get(7)?,
                time_zone_id: row.get(8)?,
                state: row.get(9)?,
                export_revision: row.get(10)?,
                created_at: row.get(11)?,
                updated_at: row.get(12)?,
            })
        })?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    pub fn save_note(
        &mut self,
        session_id: &str,
        markdown: &str,
        now_ts: i64,
    ) -> Result<MeetingNoteRecord, LibraryError> {
        let tx = self.conn.transaction()?;
        let existing: Option<(String, i64, i64)> = tx
            .query_row(
                "SELECT note_id, revision, created_at FROM meeting_notes WHERE session_id = ?1",
                params![session_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?;

        let (note_id, revision, created_at) = match existing {
            Some((id, rev, created)) => {
                let next_rev = rev + 1;
                tx.execute(
                    "UPDATE meeting_notes SET markdown = ?1, revision = ?2, updated_at = ?3 WHERE session_id = ?4",
                    params![markdown, next_rev, now_ts, session_id],
                )?;
                (id, next_rev, created)
            }
            None => {
                let id = Uuid::new_v4().to_string();
                let rev = 1;
                tx.execute(
                    "INSERT INTO meeting_notes(note_id, session_id, markdown, revision, created_at, updated_at)
                     VALUES(?1, ?2, ?3, ?4, ?5, ?6)",
                    params![id, session_id, markdown, rev, now_ts, now_ts],
                )?;
                (id, rev, now_ts)
            }
        };

        tx.execute(
            "UPDATE meeting_sessions SET export_revision = export_revision + 1, updated_at = ?1 WHERE session_id = ?2",
            params![now_ts, session_id],
        )?;

        tx.execute("DELETE FROM note_chunks WHERE session_id = ?1", params![session_id])?;
        for chunk in chunks(markdown, &note_id, session_id, revision) {
            tx.execute(
                "INSERT INTO note_chunks(id, session_id, note_id, note_revision, ordinal,
                                         start_offset, end_offset, start_line, end_line, text, text_folded)
                 VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
                params![
                    chunk.id,
                    chunk.session_id,
                    chunk.note_id,
                    chunk.note_revision,
                    chunk.ordinal,
                    chunk.start_offset,
                    chunk.end_offset,
                    chunk.start_line,
                    chunk.end_line,
                    chunk.text,
                    chunk.text_folded,
                ],
            )?;
        }

        tx.commit()?;
        Ok(MeetingNoteRecord {
            note_id,
            session_id: session_id.to_string(),
            markdown: markdown.to_string(),
            revision,
            created_at,
            updated_at: now_ts,
        })
    }

    pub fn get_note(&self, session_id: &str) -> Result<Option<MeetingNoteRecord>, LibraryError> {
        self.conn
            .query_row(
                "SELECT note_id, session_id, markdown, revision, created_at, updated_at
                 FROM meeting_notes WHERE session_id = ?1",
                params![session_id],
                |row| {
                    Ok(MeetingNoteRecord {
                        note_id: row.get(0)?,
                        session_id: row.get(1)?,
                        markdown: row.get(2)?,
                        revision: row.get(3)?,
                        created_at: row.get(4)?,
                        updated_at: row.get(5)?,
                    })
                },
            )
            .optional()
            .map_err(Into::into)
    }

    pub fn save_outcome(&mut self, outcome: &MeetingOutcomeRecord) -> Result<(), LibraryError> {
        let tx = self.conn.transaction()?;
        tx.execute(
            "INSERT INTO meeting_outcomes (
                outcome_id, session_id, state, payload_json, revision,
                generation_owner, error_code, created_at, updated_at
            ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
            ON CONFLICT(session_id) DO UPDATE SET
                state = excluded.state,
                payload_json = excluded.payload_json,
                revision = excluded.revision,
                generation_owner = excluded.generation_owner,
                error_code = excluded.error_code,
                updated_at = excluded.updated_at",
            params![
                outcome.outcome_id,
                outcome.session_id,
                outcome.state,
                outcome.payload_json,
                outcome.revision,
                outcome.generation_owner,
                outcome.error_code,
                outcome.created_at,
                outcome.updated_at,
            ],
        )?;
        tx.execute(
            "INSERT OR REPLACE INTO meeting_outcome_versions(outcome_id, revision, session_id, payload_json, saved_at)
             VALUES(?1, ?2, ?3, ?4, ?5)",
            params![
                outcome.outcome_id,
                outcome.revision,
                outcome.session_id,
                outcome.payload_json.as_bytes(),
                outcome.updated_at,
            ],
        )?;
        tx.execute(
            "UPDATE meeting_sessions SET export_revision = export_revision + 1, updated_at = ?1 WHERE session_id = ?2",
            params![outcome.updated_at, outcome.session_id],
        )?;
        tx.commit()?;
        Ok(())
    }

    pub fn get_outcome_by_id(
        &self,
        outcome_id: &str,
    ) -> Result<Option<MeetingOutcomeRecord>, LibraryError> {
        self.conn
            .query_row(
                "SELECT outcome_id, session_id, state, payload_json, revision,
                        generation_owner, error_code, created_at, updated_at
                 FROM meeting_outcomes WHERE outcome_id = ?1",
                params![outcome_id],
                |row| {
                    Ok(MeetingOutcomeRecord {
                        outcome_id: row.get(0)?,
                        session_id: row.get(1)?,
                        state: row.get(2)?,
                        payload_json: row.get(3)?,
                        revision: row.get(4)?,
                        generation_owner: row.get(5)?,
                        error_code: row.get(6)?,
                        created_at: row.get(7)?,
                        updated_at: row.get(8)?,
                    })
                },
            )
            .optional()
            .map_err(Into::into)
    }

    pub fn upsert_task(&mut self, task: &MeetingTaskRecord) -> Result<(), LibraryError> {
        self.conn.execute(
            "INSERT INTO meeting_tasks(task_id, outcome_id, ordinal, payload_json)
             VALUES(?1, ?2, ?3, ?4)
             ON CONFLICT(task_id) DO UPDATE SET
                ordinal = excluded.ordinal,
                payload_json = excluded.payload_json",
            params![
                task.task_id,
                task.outcome_id,
                task.ordinal,
                task.payload_json.as_bytes()
            ],
        )?;
        Ok(())
    }

    pub fn list_tasks(&self, outcome_id: Option<&str>, limit: usize) -> Result<Vec<MeetingTaskRecord>, LibraryError> {
        let mut results = Vec::new();
        if let Some(oid) = outcome_id {
            let mut stmt = self.conn.prepare(
                "SELECT task_id, outcome_id, ordinal, payload_json FROM meeting_tasks
                 WHERE outcome_id = ?1 ORDER BY ordinal ASC LIMIT ?2",
            )?;
            let rows = stmt.query_map(params![oid, limit as i64], |r| {
                let bytes: Vec<u8> = r.get(3)?;
                Ok(MeetingTaskRecord {
                    task_id: r.get(0)?,
                    outcome_id: r.get(1)?,
                    ordinal: r.get(2)?,
                    payload_json: String::from_utf8_lossy(&bytes).into_owned(),
                })
            })?;
            for row in rows {
                results.push(row?);
            }
        } else {
            let mut stmt = self.conn.prepare(
                "SELECT task_id, outcome_id, ordinal, payload_json FROM meeting_tasks
                 ORDER BY outcome_id ASC, ordinal ASC LIMIT ?1",
            )?;
            let rows = stmt.query_map(params![limit as i64], |r| {
                let bytes: Vec<u8> = r.get(3)?;
                Ok(MeetingTaskRecord {
                    task_id: r.get(0)?,
                    outcome_id: r.get(1)?,
                    ordinal: r.get(2)?,
                    payload_json: String::from_utf8_lossy(&bytes).into_owned(),
                })
            })?;
            for row in rows {
                results.push(row?);
            }
        }
        Ok(results)
    }

    pub fn enqueue_export(
        &mut self,
        destination_id: &str,
        session_id: &str,
        desired_revision: i64,
        desired_config_revision: i64,
        now_ts: i64,
    ) -> Result<(), LibraryError> {
        self.conn.execute(
            "INSERT INTO export_outbox(destination_id, session_id, desired_revision, desired_config_revision,
                                       attempt_count, next_attempt_at, paused, last_error_code, updated_at)
             VALUES(?1, ?2, ?3, ?4, 0, ?5, 0, NULL, ?5)
             ON CONFLICT(destination_id, session_id) DO UPDATE SET
                desired_revision = MAX(export_outbox.desired_revision, excluded.desired_revision),
                desired_config_revision = excluded.desired_config_revision,
                next_attempt_at = excluded.next_attempt_at,
                paused = 0,
                updated_at = excluded.updated_at",
            params![destination_id, session_id, desired_revision, desired_config_revision, now_ts],
        )?;
        Ok(())
    }

    pub fn due_outbox_items(&self, now_ts: i64, limit: usize) -> Result<Vec<ExportOutboxItem>, LibraryError> {
        let mut stmt = self.conn.prepare(
            "SELECT destination_id, session_id, desired_revision, desired_config_revision,
                    attempt_count, next_attempt_at, paused, last_error_code
             FROM export_outbox
             WHERE paused = 0 AND next_attempt_at <= ?1
             ORDER BY next_attempt_at ASC
             LIMIT ?2",
        )?;
        let rows = stmt.query_map(params![now_ts, limit as i64], |r| {
            let paused_i: i64 = r.get(6)?;
            Ok(ExportOutboxItem {
                destination_id: r.get(0)?,
                session_id: r.get(1)?,
                desired_revision: r.get(2)?,
                desired_config_revision: r.get(3)?,
                attempt_count: r.get(4)?,
                next_attempt_at: r.get(5)?,
                paused: paused_i != 0,
                last_error_code: r.get(7)?,
            })
        })?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    pub fn search(&self, query: &str, limit: usize) -> Result<Vec<SearchHit>, LibraryError> {
        let needle = folded(query.trim());
        if needle.is_empty() {
            return Ok(Vec::new());
        }
        let pattern = format!("%{}%", sql_like_escaped(&needle));
        let mut hits = Vec::new();

        {
            let mut stmt = self.conn.prepare(
                "SELECT session_id, title FROM meeting_sessions
                 WHERE title_folded LIKE ?1 ESCAPE '\\'
                 ORDER BY started_at DESC LIMIT ?2",
            )?;
            let rows = stmt.query_map(params![&pattern, limit as i64], |r| {
                let sid: String = r.get(0)?;
                let title: String = r.get(1)?;
                Ok(SearchHit {
                    kind: SearchKind::Meeting,
                    id: format!("session:{sid}"),
                    session_id: sid,
                    title: title.clone(),
                    snippet: title,
                })
            })?;
            for row in rows {
                hits.push(row?);
            }
        }

        if hits.len() < limit {
            let rem = (limit - hits.len()) as i64;
            let mut stmt = self.conn.prepare(
                "SELECT nc.id, nc.session_id, ms.title, nc.text
                 FROM note_chunks nc
                 JOIN meeting_sessions ms ON ms.session_id = nc.session_id
                 WHERE nc.text_folded LIKE ?1 ESCAPE '\\'
                 ORDER BY nc.note_revision DESC, nc.ordinal ASC
                 LIMIT ?2",
            )?;
            let rows = stmt.query_map(params![&pattern, rem], |r| {
                Ok(SearchHit {
                    kind: SearchKind::Note,
                    id: r.get(0)?,
                    session_id: r.get(1)?,
                    title: r.get(2)?,
                    snippet: r.get(3)?,
                })
            })?;
            for row in rows {
                hits.push(row?);
            }
        }

        Ok(hits)
    }

    /// Single indexed SQL query returning pre-truncated note previews (`<= 160` chars)
    /// so Meeting History UI renders without per-click Markdown recomputation (`569ea5b9` parity).
    pub fn list_history_summaries(
        &self,
        limit: usize,
    ) -> Result<Vec<MeetingHistorySummary>, LibraryError> {
        let mut stmt = self.conn.prepare(
            "SELECT ms.session_id, ms.title, ms.invitation, ms.started_at, ms.ended_at,
                    ms.state, COALESCE(mn.markdown, ''), COALESCE(mn.revision, 0)
             FROM meeting_sessions ms
             LEFT JOIN meeting_notes mn ON mn.session_id = ms.session_id
             ORDER BY ms.started_at DESC, ms.updated_at DESC
             LIMIT ?1",
        )?;
        let rows = stmt.query_map(params![limit as i64], |r| {
            let markdown: String = r.get(6)?;
            let preview: String = markdown
                .split_whitespace()
                .collect::<Vec<_>>()
                .join(" ")
                .chars()
                .take(160)
                .collect();
            Ok(MeetingHistorySummary {
                session_id: r.get(0)?,
                title: r.get(1)?,
                invitation: r.get(2)?,
                started_at: r.get(3)?,
                ended_at: r.get(4)?,
                state: r.get(5)?,
                note_preview: preview,
                note_revision: r.get(7)?,
            })
        })?;
        Ok(rows.collect::<Result<Vec<_>, _>>()?)
    }

    pub fn export_session_to_obsidian(
        &self,
        session_id: &str,
        vault_dir: &Path,
        backup_dir: &Path,
    ) -> Result<String, LibraryError> {
        let session = self
            .conn
            .query_row(
                "SELECT title, started_at FROM meeting_sessions WHERE session_id = ?1",
                params![session_id],
                |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)),
            )
            .optional()?
            .ok_or_else(|| LibraryError::NotFound(format!("session {session_id}")))?;

        let note_md = self
            .get_note(session_id)?
            .map(|n| n.markdown)
            .unwrap_or_default();

        let started_dt = chrono::DateTime::from_timestamp(session.1, 0).unwrap_or_else(Utc::now);
        let safe_name: String = session
            .0
            .chars()
            .map(|c| {
                if c.is_alphanumeric() || c == '-' || c == '_' || c == ' ' {
                    c
                } else {
                    '_'
                }
            })
            .collect();
        let file_stem = safe_name.trim();
        let rel_name = if file_stem.is_empty() {
            format!("Meetings/{session_id}.md")
        } else {
            format!("Meetings/{file_stem}.md")
        };

        let block = crate::obsidian::ObsidianExporter::render_session_block(
            session_id,
            &session.0,
            started_dt,
            &note_md,
            None,
        );
        let exporter = crate::obsidian::ObsidianExporter::new(vault_dir, backup_dir);
        let res = exporter.export_session(&rel_name, session_id, &block, None, true)?;
        Ok(res.written_path.to_string_lossy().into_owned())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn persists_notes_and_finds_cyrillic_case_insensitively() {
        let dir = tempdir().unwrap();
        let db = dir.path().join("library.sqlite3");
        let sid = Uuid::new_v4().to_string();
        {
            let mut store = MeetingLibraryStore::open(&db).unwrap();
            assert_eq!(store.schema_version().unwrap(), CURRENT_VERSION);
            store
                .upsert_session(&MeetingSessionRecord {
                    session_id: sid.clone(),
                    title: "Еженедельная репетиция".into(),
                    invitation: Some("https://rock.glowsoft.ru/jams/test".into()),
                    room_identity: Some("rock-test".into()),
                    calendar_series_id: None,
                    continuation_id: None,
                    started_at: 1_700_000_000,
                    ended_at: None,
                    time_zone_id: "Europe/Moscow".into(),
                    state: "active".into(),
                    export_revision: 0,
                    created_at: 1_700_000_000,
                    updated_at: 1_700_000_000,
                })
                .unwrap();
            let note = store
                .save_note(&sid, "Обсудили запуск Windows версии.", 1_700_000_010)
                .unwrap();
            assert_eq!(note.revision, 1);
            let note2 = store
                .save_note(&sid, "Обсудили запуск Windows версии и DirectML.", 1_700_000_020)
                .unwrap();
            assert_eq!(note2.revision, 2);
        }

        let reopened = MeetingLibraryStore::open(&db).unwrap();
        let hits = reopened.search("WINDOWS", 20).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].kind, SearchKind::Note);

        let cyrillic = reopened.search("РЕПЕТИЦИЯ", 20).unwrap();
        assert_eq!(cyrillic.len(), 1);
        assert_eq!(cyrillic[0].kind, SearchKind::Meeting);

        let summaries = reopened.list_history_summaries(10).unwrap();
        assert_eq!(summaries.len(), 1);
        assert_eq!(summaries[0].note_revision, 2);
        assert!(summaries[0].note_preview.contains("DirectML"));

        let loaded = reopened.get_note(&sid).unwrap().unwrap();
        assert_eq!(loaded.revision, 2);

        let vault = dir.path().join("Vault");
        let backups = dir.path().join("Backups");
        let exported = reopened
            .export_session_to_obsidian(&sid, &vault, &backups)
            .unwrap();
        let content = std::fs::read_to_string(exported).unwrap();
        assert!(content.contains("rocknroll:begin:"));
        assert!(content.contains("DirectML"));
    }
}
