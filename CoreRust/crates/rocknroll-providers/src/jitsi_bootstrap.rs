use crate::tls::build_http_client;
use reqwest::{header, Client};
use rocknroll_domain::{parse_jitsi_config_js, JitsiServerConfig, JitsiTarget};
use serde::{Deserialize, Serialize};
use std::time::Duration;
use thiserror::Error;
use uuid::Uuid;

const MAX_CONFIG_JS_BYTES: usize = 262_144;
const USER_AGENT: &str = "RockNRoll/0.3.0";

#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum JitsiBootstrapError {
    #[error("Could not reach Jitsi Meet configuration.")]
    Unavailable,
    #[error("Invalid Jitsi invitation URL: {0}")]
    InvalidTarget(String),
    #[error("Network error during Jitsi discovery: {0}")]
    Transport(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JitsiPreparedRoom {
    pub target: JitsiTarget,
    pub config: JitsiServerConfig,
    pub endpoint_id: String,
    pub xmpp_domain: String,
    pub muc_room_jid: String,
    pub focus_jid: String,
    pub display_name: String,
}

#[derive(Clone)]
pub struct JitsiBootstrapService {
    client: Client,
}

impl Default for JitsiBootstrapService {
    fn default() -> Self {
        Self::new()
    }
}

impl JitsiBootstrapService {
    pub fn new() -> Self {
        let client = build_http_client(Duration::from_secs(10)).expect("valid reqwest client");
        Self { client }
    }

    pub async fn discover(&self, target: &JitsiTarget) -> Result<JitsiServerConfig, JitsiBootstrapError> {
        for candidate in target.config_candidate_urls() {
            let resp = match self
                .client
                .get(candidate.clone())
                .header(header::ACCEPT, "application/javascript, text/javascript, */*;q=0.1")
                .header(header::CACHE_CONTROL, "no-store")
                .header(header::USER_AGENT, USER_AGENT)
                .send()
                .await
            {
                Ok(r) => r,
                Err(_) => continue,
            };
            if !resp.status().is_success() {
                continue;
            }
            let bytes = match resp.bytes().await {
                Ok(b) if b.len() <= MAX_CONFIG_JS_BYTES => b,
                _ => continue,
            };
            let mut base_url = candidate.clone();
            let trimmed_path = candidate
                .path()
                .strip_suffix("/config.js")
                .unwrap_or("");
            base_url.set_path(trimmed_path);
            base_url.set_query(None);
            base_url.set_fragment(None);
            if let Some(cfg) = parse_jitsi_config_js(&bytes, &base_url) {
                return Ok(cfg);
            }
        }
        Err(JitsiBootstrapError::Unavailable)
    }

    pub async fn prepare(
        &self,
        target: &JitsiTarget,
        display_name: &str,
    ) -> Result<JitsiPreparedRoom, JitsiBootstrapError> {
        let config = self.discover(target).await?;
        let endpoint_id = Uuid::new_v4().simple().to_string()[..8].to_string();
        let xmpp_domain = if target.jwt.is_some() {
            config.domain.clone()
        } else {
            config
                .anonymous_domain
                .clone()
                .unwrap_or_else(|| config.domain.clone())
        };
        let muc_room_jid = format!("{}@{}", target.muc_room_name(), config.muc_domain);
        let focus_jid = config.focus_domain.clone();

        Ok(JitsiPreparedRoom {
            target: target.clone(),
            config,
            endpoint_id,
            xmpp_domain,
            muc_room_jid,
            focus_jid,
            display_name: if display_name.trim().is_empty() {
                "Guest".to_string()
            } else {
                display_name.trim().to_string()
            },
        })
    }
}
