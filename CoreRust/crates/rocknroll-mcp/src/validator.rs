use crate::contracts::McpToolDef;
use chrono::{DateTime, FixedOffset};
use serde_json::{Map, Value};
use std::collections::HashSet;
use thiserror::Error;
use uuid::Uuid;

#[derive(Debug, Error, Clone, PartialEq, Eq)]
#[error("INVALID_ARGUMENT ({field}: {reason})")]
pub struct ValidationError {
    pub field: String,
    pub reason: &'static str,
}

impl ValidationError {
    pub fn new(field: impl Into<String>, reason: &'static str) -> Self {
        Self {
            field: field.into(),
            reason,
        }
    }
}

pub fn validate_arguments(
    tool: &McpToolDef,
    raw_args: Option<&Value>,
) -> Result<Map<String, Value>, ValidationError> {
    let map = match raw_args {
        None => Map::new(),
        Some(Value::Object(m)) => m.clone(),
        Some(Value::Null) => return Err(ValidationError::new("arguments", "null")),
        Some(_) => return Err(ValidationError::new("arguments", "type")),
    };

    let props = tool
        .input_schema
        .get("properties")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();

    let required: HashSet<&str> = tool
        .input_schema
        .get("required")
        .and_then(|v| v.as_array())
        .map(|arr| arr.iter().filter_map(|v| v.as_str()).collect())
        .unwrap_or_default();

    if tool
        .input_schema
        .get("additionalProperties")
        .and_then(|v| v.as_bool())
        == Some(false)
    {
        for key in map.keys() {
            if !props.contains_key(key) {
                return Err(ValidationError::new(key, "unknown_field"));
            }
        }
    }

    for req in &required {
        if !map.contains_key(*req) {
            return Err(ValidationError::new(*req, "required"));
        }
    }

    for (key, val) in &map {
        if val.is_null() {
            return Err(ValidationError::new(key, "null"));
        }
        let Some(prop_schema) = props.get(key) else {
            continue;
        };
        validate_value(key, val, prop_schema, required.contains(key.as_str()))?;
    }

    if let (Some(from_v), Some(to_v)) = (map.get("from").and_then(|v| v.as_str()), map.get("to").and_then(|v| v.as_str())) {
        let from_dt = DateTime::<FixedOffset>::parse_from_rfc3339(from_v)
            .map_err(|_| ValidationError::new("from", "format"))?;
        let to_dt = DateTime::<FixedOffset>::parse_from_rfc3339(to_v)
            .map_err(|_| ValidationError::new("to", "format"))?;
        if from_dt >= to_dt {
            return Err(ValidationError::new("from", "range"));
        }
    }

    Ok(map)
}

fn validate_value(
    field: &str,
    val: &Value,
    schema: &Value,
    is_required: bool,
) -> Result<(), ValidationError> {
    if val.is_null() {
        return Err(ValidationError::new(field, "null"));
    }
    let ty = schema.get("type").and_then(|v| v.as_str()).unwrap_or("");
    match ty {
        "string" => {
            let s = val.as_str().ok_or_else(|| ValidationError::new(field, "type"))?;
            if let Some(min_len) = schema.get("minLength").and_then(|v| v.as_u64()) {
                if s.trim().is_empty() && min_len >= 1 && (is_required || field == "query" || field == "prompt") {
                    return Err(ValidationError::new(field, "empty"));
                }
                if s.chars().count() < min_len as usize {
                    return Err(ValidationError::new(field, "empty"));
                }
            }
            if let Some(enum_vals) = schema.get("enum").and_then(|v| v.as_array()) {
                if !enum_vals.iter().any(|e| e.as_str() == Some(s)) {
                    return Err(ValidationError::new(field, "enum"));
                }
            }
            if let Some(fmt) = schema.get("format").and_then(|v| v.as_str()) {
                match fmt {
                    "date-time" => {
                        DateTime::<FixedOffset>::parse_from_rfc3339(s)
                            .map_err(|_| ValidationError::new(field, "format"))?;
                    }
                    "uuid" => {
                        Uuid::parse_str(s).map_err(|_| ValidationError::new(field, "format"))?;
                    }
                    _ => {}
                }
            }
        }
        "integer" => {
            let n = val.as_i64().ok_or_else(|| ValidationError::new(field, "type"))?;
            if let Some(min) = schema.get("minimum").and_then(|v| v.as_i64()) {
                if n < min {
                    return Err(ValidationError::new(field, "range"));
                }
            }
            if let Some(max) = schema.get("maximum").and_then(|v| v.as_i64()) {
                if n > max {
                    return Err(ValidationError::new(field, "range"));
                }
            }
        }
        "number" => {
            if !val.is_number() {
                return Err(ValidationError::new(field, "type"));
            }
        }
        "boolean" => {
            if !val.is_boolean() {
                return Err(ValidationError::new(field, "type"));
            }
        }
        "array" => {
            let arr = val.as_array().ok_or_else(|| ValidationError::new(field, "type"))?;
            if let Some(items) = schema.get("items") {
                for item in arr {
                    validate_value(field, item, items, false)?;
                }
            }
        }
        "object" => {
            let obj = val.as_object().ok_or_else(|| ValidationError::new(field, "type"))?;
            if let Some(props) = schema.get("properties").and_then(|v| v.as_object()) {
                if schema.get("additionalProperties").and_then(|v| v.as_bool()) == Some(false) {
                    for k in obj.keys() {
                        if !props.contains_key(k) {
                            return Err(ValidationError::new(k, "unknown_field"));
                        }
                    }
                }
                for (k, v) in obj {
                    if let Some(sub) = props.get(k) {
                        validate_value(k, v, sub, false)?;
                    }
                }
            }
        }
        _ => {}
    }
    Ok(())
}
