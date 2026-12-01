use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

pub const MCP_PROTOCOL_VERSION: &str = "2025-03-26";
pub const MCP_SERVER_VERSION: &str = "0.3.0";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum McpProfile {
    Native,
    Offline,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpAnnotations {
    pub read_only_hint: bool,
    pub destructive_hint: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct McpToolDef {
    pub name: String,
    pub description: String,
    pub input_schema: Value,
    pub annotations: McpAnnotations,
}

fn tool(name: &str, description: &str, read_only: bool, input_schema: Value) -> McpToolDef {
    McpToolDef {
        name: name.to_string(),
        description: description.to_string(),
        input_schema,
        annotations: McpAnnotations {
            read_only_hint: read_only,
            destructive_hint: !read_only,
        },
    }
}

fn obj(properties: Value, required: &[&str]) -> Value {
    json!({
        "type": "object",
        "properties": properties,
        "required": required,
        "additionalProperties": false
    })
}

/// Full 28-tool Native profile matching `NativeMacGuest/MCP/MCPToolSchemas.swift`.
pub fn native_tools() -> Vec<McpToolDef> {
    vec![
        tool("rocknroll_status", "Report native backend, capabilities and app state.", true, obj(json!({}), &[])),
        tool("rocknroll_list_meetings", "List and count meetings.", true, obj(json!({
            "from": { "type": "string", "format": "date-time" },
            "to": { "type": "string", "format": "date-time" },
            "query": { "type": "string" },
            "kind": { "type": "string", "enum": ["attended", "active", "favorite", "recent", "calendar", "outcome"] },
            "date_field": { "type": "string", "enum": ["date", "started_at", "ended_at"] },
            "sort_by": { "type": "string", "enum": ["date", "started_at", "ended_at", "title"] },
            "sort_order": { "type": "string", "enum": ["asc", "desc"] },
            "limit": { "type": "integer", "minimum": 1, "maximum": 100 },
            "cursor": { "type": "string" }
        }), &[])),
        tool("rocknroll_get_meeting", "Get one native meeting record.", true, obj(json!({
            "meeting_id": { "type": "string", "minLength": 1 }
        }), &["meeting_id"])),
        tool("rocknroll_get_transcript", "Read an active or saved session transcript.", true, obj(json!({
            "meeting_id": { "type": "string", "minLength": 1 },
            "from": { "type": "string", "format": "date-time" },
            "to": { "type": "string", "format": "date-time" },
            "limit": { "type": "integer", "minimum": 1, "maximum": 100 },
            "cursor": { "type": "string" }
        }), &["meeting_id"])),
        tool("rocknroll_get_outcome", "Get one stored historical outcome by outcome ID.", true, obj(json!({
            "outcome_id": { "type": "string", "minLength": 1 }
        }), &["outcome_id"])),
        tool("rocknroll_get_notes", "Get raw Markdown note for one meeting (read-only).", true, obj(json!({
            "meeting_id": { "type": "string", "minLength": 1 }
        }), &["meeting_id"])),
        tool("rocknroll_list_tasks", "List tasks from native meeting outcomes.", true, obj(json!({
            "meeting_id": { "type": "string" },
            "done": { "type": "boolean" },
            "owner": { "type": "string" },
            "limit": { "type": "integer", "minimum": 1, "maximum": 100 },
            "cursor": { "type": "string" }
        }), &[])),
        tool("rocknroll_search", "Search native meetings, outcomes, tasks, transcripts and notes.", true, obj(json!({
            "query": { "type": "string", "minLength": 1 },
            "types": { "type": "array", "items": { "type": "string", "enum": ["meeting", "outcome", "task", "transcript", "note"] } },
            "limit": { "type": "integer", "minimum": 1, "maximum": 100 },
            "cursor": { "type": "string" }
        }), &["query"])),
        tool("rocknroll_get_settings", "Read allowlisted native settings.", true, obj(json!({
            "sections": { "type": "array", "items": { "type": "string", "enum": ["app", "attention", "meeting"] } },
            "meeting_id": { "type": "string" }
        }), &[])),
        tool("rocknroll_control_meeting", "Request a bound native meeting control.", false, obj(json!({
            "action_id": { "type": "string", "format": "uuid" },
            "meeting_id": { "type": "string", "minLength": 1 },
            "desired_state": { "type": "object", "properties": {
                "leave": { "type": "boolean" },
                "microphone": { "type": "boolean" },
                "camera": { "type": "boolean" }
            }, "additionalProperties": false }
        }), &["action_id", "meeting_id"])),
        tool("rocknroll_set_favorite", "Star or unstar a room.", false, obj(json!({
            "action_id": { "type": "string", "format": "uuid" },
            "room_id": { "type": "string", "minLength": 1 },
            "favorite": { "type": "boolean" },
            "expected_revision": { "type": "string" }
        }), &["action_id", "room_id", "favorite"])),
        tool("rocknroll_update_task", "Update an allowlisted task field.", false, obj(json!({
            "task_id": { "type": "string", "minLength": 1 },
            "action_id": { "type": "string", "format": "uuid" },
            "expected_revision": { "type": "string" },
            "text": { "type": "string" },
            "owner": { "type": "string" },
            "done": { "type": "boolean" },
            "due_day": { "type": "string" },
            "jira_status": { "type": "string" },
            "sync_to_jira": { "type": "boolean" }
        }), &["task_id", "action_id"])),
        tool("rocknroll_update_settings", "Update allowlisted attention settings.", false, obj(json!({
            "action_id": { "type": "string", "format": "uuid" },
            "expected_revision": { "type": "string" },
            "sections": { "type": "object", "properties": {
                "attention": { "type": "object", "properties": {
                    "judge_enabled": { "type": "boolean" },
                    "pause_on_battery": { "type": "boolean" },
                    "draft_replies": { "type": "boolean" },
                    "local_drafts": { "type": "boolean" },
                    "push_to_talk": { "type": "boolean" },
                    "talk_back": { "type": "boolean" },
                    "generate_outcomes": { "type": "boolean" },
                    "remote_outcomes": { "type": "boolean" }
                }, "additionalProperties": false }
            }, "additionalProperties": false }
        }), &["action_id"])),
        tool("rocknroll_run_assistant", "Run a safe in-app assistant prompt.", false, obj(json!({
            "action_id": { "type": "string", "format": "uuid" },
            "prompt": { "type": "string", "minLength": 1 },
            "meeting_id": { "type": "string" },
            "conversation_id": { "type": "string" }
        }), &["action_id", "prompt"])),
        tool("rocknroll_create_task", "Create a task in an outcome or standalone bucket.", false, obj(json!({
            "action_id": { "type": "string", "format": "uuid" },
            "title": { "type": "string", "minLength": 1 },
            "meeting_id": { "type": "string" },
            "owner": { "type": "string" },
            "due_day": { "type": "string" },
            "notes": { "type": "string" },
            "sync_to_jira": { "type": "boolean" }
        }), &["action_id", "title"])),
        tool("rocknroll_schedule_meeting", "Schedule a calendar meeting.", false, obj(json!({
            "action_id": { "type": "string", "format": "uuid" },
            "title": { "type": "string", "minLength": 1 },
            "start_at": { "type": "string", "format": "date-time" },
            "end_at": { "type": "string", "format": "date-time" },
            "meeting_url": { "type": "string" },
            "agenda_notes": { "type": "string" },
            "calendar_id": { "type": "string" }
        }), &["action_id", "title", "start_at", "end_at"])),
        tool("rocknroll_update_meeting_artifacts", "Update summary, decisions, open questions, or tasks.", false, obj(json!({
            "action_id": { "type": "string", "format": "uuid" },
            "meeting_id": { "type": "string", "minLength": 1 },
            "summary_append": { "type": "string" },
            "replace_summary": { "type": "string" },
            "decisions": { "type": "array", "items": { "type": "string" } },
            "open_questions": { "type": "array", "items": { "type": "string" } },
            "action_items": { "type": "array", "items": { "type": "object" } }
        }), &["action_id", "meeting_id"])),
        tool("rocknroll_list_skills", "List Obsidian-backed assistant skills.", true, obj(json!({}), &[])),
        tool("rocknroll_get_skill", "Read one assistant skill definition.", true, obj(json!({
            "skill_id": { "type": "string", "minLength": 1 }
        }), &["skill_id"])),
        tool("rocknroll_upsert_skill", "Create or update an assistant skill Markdown file.", false, obj(json!({
            "action_id": { "type": "string", "format": "uuid" },
            "skill_id": { "type": "string", "minLength": 1 },
            "markdown": { "type": "string", "minLength": 1 }
        }), &["action_id", "skill_id", "markdown"])),
        tool("rocknroll_search_knowledge", "Search Obsidian knowledge files on demand.", true, obj(json!({
            "query": { "type": "string", "minLength": 1 },
            "limit": { "type": "integer", "minimum": 1, "maximum": 100 }
        }), &["query"])),
        tool("rocknroll_manage_people", "Look up or update team member Jira/voice mappings.", false, obj(json!({
            "action_id": { "type": "string", "format": "uuid" },
            "operation": { "type": "string", "enum": ["lookup", "upsert"] },
            "name": { "type": "string", "minLength": 1 },
            "jira_handle": { "type": "string" },
            "voice_approved": { "type": "boolean" }
        }), &["action_id", "operation", "name"])),
        tool("rocknroll_control_board", "Control and share the in-app Assistant Board browser.", false, obj(json!({
            "action_id": { "type": "string", "format": "uuid" },
            "action": { "type": "string", "enum": ["open_url", "share_to_meeting", "stop_share", "scroll", "filter", "click", "click_at", "highlight", "inspect", "snapshot"] },
            "url": { "type": "string" },
            "selector": { "type": "string" },
            "query": { "type": "string" },
            "x": { "type": "number" },
            "y": { "type": "number" }
        }), &["action_id", "action"])),
        tool("rocknroll_join_meetings", "Batch-join meetings by title/keyword queries.", false, obj(json!({
            "action_id": { "type": "string", "format": "uuid" },
            "queries": { "type": "array", "items": { "type": "string" } },
            "skill_id": { "type": "string" },
            "voice_facilitation": { "type": "boolean" }
        }), &["action_id", "queries"])),
        tool("rocknroll_jira_action", "Search Jira issues or post comments.", false, obj(json!({
            "action_id": { "type": "string", "format": "uuid" },
            "operation": { "type": "string", "enum": ["search", "comment"] },
            "jql": { "type": "string" },
            "issue_key": { "type": "string" },
            "comment": { "type": "string" }
        }), &["action_id", "operation"])),
        tool("rocknroll_list_role_presets", "List specialized Markdown Role Presets.", true, obj(json!({
            "skill_id": { "type": "string" }
        }), &[])),
        tool("rocknroll_list_expert_opinions", "List Expert Opinion blocks for a session.", true, obj(json!({
            "session_id": { "type": "string", "minLength": 1 }
        }), &["session_id"])),
        tool("rocknroll_generate_expert_opinion", "Generate or regenerate an Expert Opinion block.", false, obj(json!({
            "action_id": { "type": "string", "format": "uuid" },
            "session_id": { "type": "string", "minLength": 1 },
            "skill_id": { "type": "string", "minLength": 1 },
            "preset_id": { "type": "string" },
            "make_primary": { "type": "boolean" }
        }), &["action_id", "session_id", "skill_id"])),
    ]
}

/// Offline read-only profile matching `mcp/CONTRACTS.md` (7 tools + `note` support).
pub fn offline_tools() -> Vec<McpToolDef> {
    vec![
        tool("rocknroll_status", "Report offline library status and schema version.", true, obj(json!({}), &[])),
        tool("rocknroll_list_meetings", "List cached meetings, outcomes, or notes.", true, obj(json!({
            "from": { "type": "string", "format": "date-time" },
            "to": { "type": "string", "format": "date-time" },
            "query": { "type": "string" },
            "kind": { "type": "string", "enum": ["calendar", "outcome", "transcript_fragment", "note"] },
            "limit": { "type": "integer", "minimum": 1, "maximum": 100 },
            "cursor": { "type": "string" }
        }), &[])),
        tool("rocknroll_get_meeting", "Get one cached meeting record.", true, obj(json!({
            "meeting_id": { "type": "string", "minLength": 1 }
        }), &["meeting_id"])),
        tool("rocknroll_get_transcript", "Read partial cached transcript fragments.", true, obj(json!({
            "meeting_id": { "type": "string", "minLength": 1 },
            "from": { "type": "string", "format": "date-time" },
            "to": { "type": "string", "format": "date-time" },
            "limit": { "type": "integer", "minimum": 1, "maximum": 100 },
            "cursor": { "type": "string" }
        }), &["meeting_id"])),
        tool("rocknroll_get_outcome", "Get one cached outcome by outcome ID.", true, obj(json!({
            "outcome_id": { "type": "string", "minLength": 1 }
        }), &["outcome_id"])),
        tool("rocknroll_list_tasks", "List cached tasks.", true, obj(json!({
            "meeting_id": { "type": "string" },
            "done": { "type": "boolean" },
            "owner": { "type": "string" },
            "limit": { "type": "integer", "minimum": 1, "maximum": 100 },
            "cursor": { "type": "string" }
        }), &[])),
        tool("rocknroll_search", "Search cached meetings, outcomes, tasks, transcripts, and notes.", true, obj(json!({
            "query": { "type": "string", "minLength": 1 },
            "types": { "type": "array", "items": { "type": "string", "enum": ["meeting", "outcome", "task", "transcript", "note"] } },
            "from": { "type": "string", "format": "date-time" },
            "to": { "type": "string", "format": "date-time" },
            "limit": { "type": "integer", "minimum": 1, "maximum": 100 },
            "cursor": { "type": "string" }
        }), &["query"])),
    ]
}
