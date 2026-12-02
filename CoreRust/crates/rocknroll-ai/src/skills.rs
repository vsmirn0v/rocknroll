use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AssistantSkillDoc {
    pub id: String,
    pub path: PathBuf,
    pub title: String,
    pub body: String,
    pub requires_approval: bool,
}

pub fn load_assistant_skills(data_dir: &Path) -> Vec<AssistantSkillDoc> {
    let skills_dir = data_dir.join("Assistant").join("Skills");
    let mut out = Vec::new();
    let Ok(entries) = std::fs::read_dir(&skills_dir) else {
        return out;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("md") {
            continue;
        }
        let Ok(body) = std::fs::read_to_string(&path) else {
            continue;
        };
        let id = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("skill")
            .to_string();
        let title = body
            .lines()
            .find_map(|l| l.strip_prefix("# "))
            .unwrap_or(&id)
            .trim()
            .to_string();
        out.push(AssistantSkillDoc {
            id,
            path,
            title,
            body,
            requires_approval: true,
        });
    }
    out.sort_by(|a, b| a.id.cmp(&b.id));
    out
}
