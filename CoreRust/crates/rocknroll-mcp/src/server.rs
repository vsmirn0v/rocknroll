use crate::contracts::{native_tools, offline_tools, McpProfile, McpToolDef, MCP_PROTOCOL_VERSION, MCP_SERVER_VERSION};
use crate::validator::{validate_arguments, ValidationError};
use chrono::{DateTime, Utc};
use rocknroll_library::{MeetingLibraryStore, CURRENT_VERSION};
use serde_json::{json, Map, Value};
use thiserror::Error;

const NOTES_INLINE_CAP_BYTES: usize = 12 * 1024;

#[derive(Debug, Error)]
pub enum McpToolError {
    #[error("{0}")]
    Validation(#[from] ValidationError),
    #[error("Domain error {code}: {message}")]
    Domain { code: &'static str, message: String },
    #[error("Library error: {0}")]
    Library(#[from] rocknroll_library::LibraryError),
}

pub struct McpServer {
    profile: McpProfile,
    store: MeetingLibraryStore,
}

impl McpServer {
    pub fn new(profile: McpProfile, store: MeetingLibraryStore) -> Self {
        Self { profile, store }
    }

    pub fn tools(&self) -> Vec<McpToolDef> {
        match self.profile {
            McpProfile::Native => native_tools(),
            McpProfile::Offline => offline_tools(),
        }
    }

    pub fn handle_json_rpc(&mut self, line: &str) -> Option<String> {
        let req: Value = match serde_json::from_str(line) {
            Ok(v) => v,
            Err(e) => {
                return Some(
                    json!({
                        "jsonrpc": "2.0",
                        "id": Value::Null,
                        "error": { "code": -32700, "message": format!("Parse error: {e}") }
                    })
                    .to_string(),
                );
            }
        };

        let id = req.get("id").cloned();
        let method = req.get("method").and_then(|v| v.as_str()).unwrap_or("");
        let params = req.get("params");

        if id.is_none() {
            // JSON-RPC notification (e.g. notifications/initialized) requires no reply.
            return None;
        }
        let id = id.unwrap();

        let response = match method {
            "initialize" => json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": {
                    "protocolVersion": MCP_PROTOCOL_VERSION,
                    "capabilities": { "tools": { "listChanged": false } },
                    "serverInfo": {
                        "name": "rocknroll-mcp",
                        "version": MCP_SERVER_VERSION
                    }
                }
            }),
            "tools/list" => json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": { "tools": self.tools() }
            }),
            "tools/call" => {
                let name = params
                    .and_then(|p| p.get("name"))
                    .and_then(|v| v.as_str())
                    .unwrap_or("");
                let args = params.and_then(|p| p.get("arguments"));
                match self.call_tool(name, args) {
                    Ok(payload) => json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {
                            "content": [{ "type": "text", "text": payload.to_string() }],
                            "isError": false
                        }
                    }),
                    Err(McpToolError::Validation(v)) => json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {
                            "content": [{
                                "type": "text",
                                "text": json!({
                                    "error": "INVALID_ARGUMENT",
                                    "details": { "field": v.field, "reason": v.reason }
                                }).to_string()
                            }],
                            "isError": true
                        }
                    }),
                    Err(McpToolError::Domain { code, message }) => json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {
                            "content": [{
                                "type": "text",
                                "text": json!({ "error": code, "message": message }).to_string()
                            }],
                            "isError": true
                        }
                    }),
                    Err(McpToolError::Library(e)) => json!({
                        "jsonrpc": "2.0",
                        "id": id,
                        "result": {
                            "content": [{
                                "type": "text",
                                "text": json!({ "error": "INTERNAL_ERROR", "message": e.to_string() }).to_string()
                            }],
                            "isError": true
                        }
                    }),
                }
            }
            other => json!({
                "jsonrpc": "2.0",
                "id": id,
                "error": { "code": -32601, "message": format!("Method not found: {other}") }
            }),
        };

        Some(response.to_string())
    }

    pub fn call_tool(&mut self, name: &str, args: Option<&Value>) -> Result<Value, McpToolError> {
        let tools = self.tools();
        let def = tools
            .iter()
            .find(|t| t.name == name)
            .ok_or(McpToolError::Domain {
                code: "CAPABILITY_UNAVAILABLE",
                message: format!("Unknown or unavailable tool in current profile: {name}"),
            })?;
        let validated = validate_arguments(def, args)?;

        match name {
            "rocknroll_status" => Ok(json!({
                "profile": match self.profile { McpProfile::Native => "native", McpProfile::Offline => "offline" },
                "server_version": MCP_SERVER_VERSION,
                "protocol_version": MCP_PROTOCOL_VERSION,
                "library_schema_version": self.store.schema_version().unwrap_or(CURRENT_VERSION),
                "platform": std::env::consts::OS,
                "arch": std::env::consts::ARCH
            })),
            "rocknroll_list_meetings" => self.handle_list_meetings(&validated),
            "rocknroll_get_meeting" => self.handle_get_meeting(&validated),
            "rocknroll_get_notes" => self.handle_get_notes(&validated),
            "rocknroll_get_outcome" => self.handle_get_outcome(&validated),
            "rocknroll_list_tasks" => self.handle_list_tasks(&validated),
            "rocknroll_search" => self.handle_search(&validated),
            "rocknroll_get_transcript" => Err(McpToolError::Domain {
                code: "TRANSCRIPT_UNAVAILABLE",
                message: "No transcript lines stored for this session.".into(),
            }),
            _ => Err(McpToolError::Domain {
                code: "APP_NOT_RUNNING",
                message: "This tool requires the live desktop host app.".into(),
            }),
        }
    }

    fn handle_list_meetings(&self, args: &Map<String, Value>) -> Result<Value, McpToolError> {
        let limit = args
            .get("limit")
            .and_then(|v| v.as_u64())
            .unwrap_or(20) as usize;
        let query = args
            .get("query")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_lowercase())
            .filter(|s| !s.is_empty());

        let sessions = self.store.list_sessions(200)?;
        let filtered: Vec<_> = sessions
            .into_iter()
            .filter(|s| {
                query
                    .as_ref()
                    .map(|q| s.title.to_lowercase().contains(q))
                    .unwrap_or(true)
            })
            .collect();
        let total_matches = filtered.len();
        let page: Vec<Value> = filtered
            .into_iter()
            .take(limit)
            .map(|s| {
                json!({
                    "id": format!("session:{}", s.session_id),
                    "title": s.title,
                    "state": s.state,
                    "started_at": ts_rfc3339(s.started_at),
                    "ended_at": s.ended_at.map(ts_rfc3339),
                })
            })
            .collect();

        Ok(json!({
            "items": page,
            "total_matches": total_matches,
            "unknown_date_count": 0
        }))
    }

    fn handle_get_meeting(&self, args: &Map<String, Value>) -> Result<Value, McpToolError> {
        let raw_id = args["meeting_id"].as_str().unwrap_or("");
        let Some(sid) = raw_id.strip_prefix("session:") else {
            return Err(McpToolError::Validation(ValidationError::new(
                "meeting_id",
                "format",
            )));
        };
        let Some(s) = self.store.get_session(sid)? else {
            return Err(McpToolError::Domain {
                code: "MEETING_NOT_FOUND",
                message: format!("Meeting not found: {raw_id}"),
            });
        };
        Ok(json!({
            "id": format!("session:{}", s.session_id),
            "title": s.title,
            "state": s.state,
            "started_at": ts_rfc3339(s.started_at),
            "ended_at": s.ended_at.map(ts_rfc3339),
            "time_zone_id": s.time_zone_id,
            "export_revision": s.export_revision
        }))
    }

    fn handle_get_notes(&self, args: &Map<String, Value>) -> Result<Value, McpToolError> {
        let raw_id = args["meeting_id"].as_str().unwrap_or("");
        let Some(sid) = raw_id.strip_prefix("session:") else {
            return Err(McpToolError::Validation(ValidationError::new(
                "meeting_id",
                "format",
            )));
        };
        let Some(session) = self.store.get_session(sid)? else {
            return Err(McpToolError::Domain {
                code: "MEETING_NOT_FOUND",
                message: format!("Meeting not found: {raw_id}"),
            });
        };
        let Some(note) = self.store.get_note(sid)? else {
            return Ok(json!({
                "meeting_id": raw_id,
                "has_notes": false,
                "meeting_title": session.title,
                "provenance": { "type": "personal_note" },
                "warning": "No personal notes recorded for this session."
            }));
        };
        let bytes = note.markdown.as_bytes();
        let (coverage, markdown) = if bytes.len() > NOTES_INLINE_CAP_BYTES {
            let mut end = NOTES_INLINE_CAP_BYTES;
            while !note.markdown.is_char_boundary(end) {
                end -= 1;
            }
            ("partial", note.markdown[..end].to_string())
        } else {
            ("complete", note.markdown.clone())
        };

        Ok(json!({
            "meeting_id": raw_id,
            "note_id": note.note_id,
            "has_notes": true,
            "revision": note.revision,
            "updated_at": ts_rfc3339(note.updated_at),
            "provenance": { "type": "personal_note" },
            "coverage": coverage,
            "markdown": markdown,
            "meeting_title": session.title
        }))
    }

    fn handle_get_outcome(&self, args: &Map<String, Value>) -> Result<Value, McpToolError> {
        let raw_id = args["outcome_id"].as_str().unwrap_or("");
        let oid = raw_id.strip_prefix("outcome:").unwrap_or(raw_id);
        let Some(outcome) = self.store.get_outcome_by_id(oid)? else {
            return Err(McpToolError::Domain {
                code: "OUTCOME_NOT_FOUND",
                message: format!("Outcome not found: {raw_id}"),
            });
        };
        let payload: Value = serde_json::from_str(&outcome.payload_json).unwrap_or(Value::Null);
        Ok(json!({
            "outcome_id": format!("outcome:{}", outcome.outcome_id),
            "session_id": format!("session:{}", outcome.session_id),
            "state": outcome.state,
            "revision": outcome.revision,
            "payload": payload
        }))
    }

    fn handle_list_tasks(&self, args: &Map<String, Value>) -> Result<Value, McpToolError> {
        let limit = args
            .get("limit")
            .and_then(|v| v.as_u64())
            .unwrap_or(20) as usize;
        let outcome_filter = args
            .get("meeting_id")
            .and_then(|v| v.as_str())
            .map(|s| s.strip_prefix("outcome:").unwrap_or(s));
        let tasks = self.store.list_tasks(outcome_filter, limit)?;
        let items: Vec<Value> = tasks
            .into_iter()
            .map(|t| {
                let payload: Value = serde_json::from_str(&t.payload_json).unwrap_or(Value::Null);
                json!({
                    "id": format!("task:native:{}:{}", t.outcome_id, t.task_id),
                    "meeting_id": format!("outcome:{}", t.outcome_id),
                    "payload": payload
                })
            })
            .collect();
        Ok(json!({ "items": items }))
    }

    fn handle_search(&self, args: &Map<String, Value>) -> Result<Value, McpToolError> {
        let query = args["query"].as_str().unwrap_or("");
        let limit = args
            .get("limit")
            .and_then(|v| v.as_u64())
            .unwrap_or(20) as usize;
        let hits = self.store.search(query, limit)?;
        Ok(json!({ "items": hits }))
    }
}

fn ts_rfc3339(ts: i64) -> String {
    DateTime::<Utc>::from_timestamp(ts, 0)
        .unwrap_or_else(Utc::now)
        .to_rfc3339()
}

#[cfg(test)]
mod tests {
    use super::*;
    use rocknroll_library::MeetingSessionRecord;

    #[test]
    fn validates_strictly_and_serves_notes_with_12kb_cap() {
        let mut store = MeetingLibraryStore::open_in_memory().unwrap();
        store
            .upsert_session(&MeetingSessionRecord {
                session_id: "s1".into(),
                title: "Windows Kickoff".into(),
                invitation: None,
                room_identity: None,
                calendar_series_id: None,
                continuation_id: None,
                started_at: 1_700_000_000,
                ended_at: None,
                time_zone_id: "UTC".into(),
                state: "ended".into(),
                export_revision: 0,
                created_at: 1_700_000_000,
                updated_at: 1_700_000_000,
            })
            .unwrap();
        let big_note = "A".repeat(13 * 1024);
        store.save_note("s1", &big_note, 1_700_000_010).unwrap();

        let mut srv = McpServer::new(McpProfile::Native, store);
        assert_eq!(srv.tools().len(), 28);

        // Explicit null and out-of-range limit must fail with INVALID_ARGUMENT.
        let err_null = srv
            .call_tool("rocknroll_list_meetings", Some(&json!({ "query": null })))
            .unwrap_err();
        assert!(matches!(err_null, McpToolError::Validation(v) if v.reason == "null"));

        let err_range = srv
            .call_tool("rocknroll_list_meetings", Some(&json!({ "limit": 101 })))
            .unwrap_err();
        assert!(matches!(err_range, McpToolError::Validation(v) if v.reason == "range"));

        let res = srv
            .call_tool("rocknroll_get_notes", Some(&json!({ "meeting_id": "session:s1" })))
            .unwrap();
        assert_eq!(res["coverage"], "partial");
        assert_eq!(res["markdown"].as_str().unwrap().len(), NOTES_INLINE_CAP_BYTES);
    }
}
