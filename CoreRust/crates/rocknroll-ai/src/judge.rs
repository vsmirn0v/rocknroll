use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum JudgeVerdict {
    Now,
    Soon,
    Ignore,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AttentionPromptConfig {
    pub participant_name: String,
    pub extra_rules: Vec<String>,
    pub use_english_pivot: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AttentionDecision {
    pub verdict: JudgeVerdict,
    pub reason: String,
    pub suggested_reply: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum LlmProviderKind {
    OnDeviceLlamaVulkan,
    OnDeviceLlamaCpu,
    OpenAi,
    Anthropic,
    Gemini,
    Yandex,
    Ollama,
    OpenAiCompatible,
}

pub fn build_attention_judge_prompt(
    cfg: &AttentionPromptConfig,
    recent_transcript_lines: &[String],
) -> String {
    let mut out = String::new();
    out.push_str("You are Rock'n'Roll's meeting Attention Judge for participant \"");
    out.push_str(&cfg.participant_name);
    out.push_str("\".\nClassify whether the speaker is addressing them right now: NOW, SOON, or IGNORE.\n");
    if cfg.use_english_pivot {
        out.push_str("Translate non-English context mentally to English before judging direct address.\n");
    }
    if !cfg.extra_rules.is_empty() {
        out.push_str("Extra user rules:\n");
        for rule in &cfg.extra_rules {
            out.push_str("- ");
            out.push_str(rule);
            out.push('\n');
        }
    }
    out.push_str("\nTranscript:\n");
    for line in recent_transcript_lines {
        out.push_str(line);
        out.push('\n');
    }
    out.push_str("\nRespond strictly with JSON: {\"verdict\":\"NOW|SOON|IGNORE\",\"reason\":\"...\"}");
    out
}

pub fn parse_judge_response(raw: &str) -> AttentionDecision {
    let trimmed = raw.trim();
    if let Ok(val) = serde_json::from_str::<serde_json::Value>(trimmed) {
        let v = val["verdict"].as_str().unwrap_or("IGNORE").to_ascii_uppercase();
        let verdict = match v.as_str() {
            "NOW" => JudgeVerdict::Now,
            "SOON" => JudgeVerdict::Soon,
            _ => JudgeVerdict::Ignore,
        };
        let reason = val["reason"].as_str().unwrap_or("").to_string();
        let suggested_reply = val["suggested_reply"].as_str().map(|s| s.to_string());
        return AttentionDecision {
            verdict,
            reason,
            suggested_reply,
        };
    }
    let upper = trimmed.to_ascii_uppercase();
    let verdict = if upper.contains("\"NOW\"") || upper.starts_with("NOW") {
        JudgeVerdict::Now
    } else if upper.contains("\"SOON\"") || upper.starts_with("SOON") {
        JudgeVerdict::Soon
    } else {
        JudgeVerdict::Ignore
    };
    AttentionDecision {
        verdict,
        reason: trimmed.to_string(),
        suggested_reply: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_extra_rules_prompt_and_parses_verdicts() {
        let cfg = AttentionPromptConfig {
            participant_name: "Vadim".into(),
            extra_rules: vec!["Trigger NOW if audio check is mentioned".into()],
            use_english_pivot: true,
        };
        let prompt = build_attention_judge_prompt(&cfg, &["Alex: Вадим, проверь звук?".into()]);
        assert!(prompt.contains("Extra user rules:"));
        assert!(prompt.contains("English"));

        let dec = parse_judge_response(r#"{"verdict":"NOW","reason":"Direct question"}"#);
        assert_eq!(dec.verdict, JudgeVerdict::Now);
    }
}
