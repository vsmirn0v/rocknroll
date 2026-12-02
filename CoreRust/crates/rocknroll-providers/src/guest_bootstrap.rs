use reqwest::{header, Client};
use rocknroll_domain::GuestInvitation;
use serde::{Deserialize, Serialize};
use std::time::Duration;
use thiserror::Error;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use url::Url;

const MAX_BOOTSTRAP_JSON_BYTES: usize = 1_048_576;
const USER_AGENT: &str = "RockNRoll/0.3.0";

#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum GuestBootstrapError {
    #[error("Service discovery did not return a valid HTTPS server URL.")]
    InvalidServiceDiscovery,
    #[error("Preconnect response was invalid: {0}")]
    InvalidPreconnect(String),
    #[error("This room does not provide native WebSocket signaling.")]
    UnsupportedLegacyRoom,
    #[error("Guest bootstrap returned HTTP status {0}.")]
    HttpStatus(u16),
    #[error("Network transport error during guest bootstrap: {0}")]
    Transport(String),
    #[error("WebSocket connector handshake failed: {0}")]
    WebSocket(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuestPreparedRoom {
    pub invitation_url: Url,
    pub server_url: Url,
    pub connector_url: Url,
    pub room_id: String,
    pub password: String,
    pub room_title: Option<String>,
    pub room_type: Option<String>,
    pub participant_name: String,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct JazzNextMigration {
    b2b_base_room_support: bool,
    demo_room_base_support: bool,
    demo_room_version_support: u32,
    media_without_auto_subscribe_support: bool,
    webinar_speaker_support: bool,
    webinar_viewer_support: bool,
    sdk_room_support: bool,
    sberclass_room_support: bool,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct PreconnectRequest<'a> {
    password: &'a str,
    jazz_next_migration: JazzNextMigration,
}

#[derive(Debug, Deserialize)]
struct DiscoveryResponse {
    jazz: Option<DiscoveryJazzSection>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct DiscoveryJazzSection {
    server_url: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct PreconnectResponse {
    connector_url: Option<String>,
    room_title: Option<String>,
    room_type: Option<String>,
}

#[derive(Clone)]
pub struct GuestBootstrapService {
    client: Client,
}

impl Default for GuestBootstrapService {
    fn default() -> Self {
        Self::new()
    }
}

impl GuestBootstrapService {
    pub fn new() -> Self {
        let client = crate::tls::build_http_client(Duration::from_secs(15))
            .expect("reqwest client builder should succeed");
        Self { client }
    }

    pub fn parse_discovered_server_url(raw_json: &[u8]) -> Result<Url, GuestBootstrapError> {
        if raw_json.len() > MAX_BOOTSTRAP_JSON_BYTES {
            return Err(GuestBootstrapError::InvalidServiceDiscovery);
        }
        let doc: DiscoveryResponse = serde_json::from_slice(raw_json)
            .map_err(|_| GuestBootstrapError::InvalidServiceDiscovery)?;
        let raw_url = doc
            .jazz
            .and_then(|j| j.server_url)
            .ok_or(GuestBootstrapError::InvalidServiceDiscovery)?;
        validate_https_service_url(&raw_url)
            .ok_or(GuestBootstrapError::InvalidServiceDiscovery)
    }

    pub fn parse_preconnect_response(
        raw_json: &[u8],
        invitation: &GuestInvitation,
        server_url: Url,
        participant_name: &str,
    ) -> Result<GuestPreparedRoom, GuestBootstrapError> {
        if raw_json.len() > MAX_BOOTSTRAP_JSON_BYTES {
            return Err(GuestBootstrapError::InvalidPreconnect(
                "response exceeded size limit".into(),
            ));
        }
        let resp: PreconnectResponse = serde_json::from_slice(raw_json)
            .map_err(|e| GuestBootstrapError::InvalidPreconnect(e.to_string()))?;
        let raw_connector = resp
            .connector_url
            .filter(|s| !s.trim().is_empty())
            .ok_or(GuestBootstrapError::UnsupportedLegacyRoom)?;
        let connector_url = validate_wss_connector_url(&raw_connector).ok_or_else(|| {
            GuestBootstrapError::InvalidPreconnect("invalid connectorUrl".into())
        })?;
        Ok(GuestPreparedRoom {
            invitation_url: invitation.invitation_url.clone(),
            server_url,
            connector_url,
            room_id: invitation.room_id.clone(),
            password: invitation.password.clone(),
            room_title: resp.room_title,
            room_type: resp.room_type,
            participant_name: participant_name.trim().to_string(),
        })
    }

    pub async fn discover_server(&self, origin: &Url) -> Result<Url, GuestBootstrapError> {
        if !origin.scheme().eq_ignore_ascii_case("https")
            || origin.host_str().map_or(true, |h| h.is_empty())
            || !origin.username().is_empty()
            || origin.password().is_some()
            || origin.query().is_some()
            || origin.fragment().is_some()
            || (!origin.path().is_empty() && origin.path() != "/")
        {
            return Err(GuestBootstrapError::InvalidServiceDiscovery);
        }

        let primary = origin
            .join("/.well-known/jazz-services.json")
            .map_err(|_| GuestBootstrapError::InvalidServiceDiscovery)?;
        match self.fetch_discovery_url(&primary).await {
            Ok(url) => Ok(url),
            Err(_) => {
                let fallback = origin
                    .join("/.well-known/s2b-services.json")
                    .map_err(|_| GuestBootstrapError::InvalidServiceDiscovery)?;
                self.fetch_discovery_url(&fallback).await
            }
        }
    }

    async fn fetch_discovery_url(&self, url: &Url) -> Result<Url, GuestBootstrapError> {
        let resp = self
            .client
            .get(url.clone())
            .header(header::ACCEPT, "application/json")
            .header(header::USER_AGENT, USER_AGENT)
            .send()
            .await
            .map_err(|e| GuestBootstrapError::Transport(e.to_string()))?;
        if !resp.status().is_success() {
            return Err(GuestBootstrapError::HttpStatus(resp.status().as_u16()));
        }
        let body = resp
            .bytes()
            .await
            .map_err(|e| GuestBootstrapError::Transport(e.to_string()))?;
        Self::parse_discovered_server_url(&body)
    }

    pub async fn prepare(
        &self,
        invitation: &GuestInvitation,
        participant_name: &str,
    ) -> Result<GuestPreparedRoom, GuestBootstrapError> {
        let server_url = self.discover_server(&invitation.origin).await?;
        let mut preconnect_url = server_url.clone();
        preconnect_url
            .path_segments_mut()
            .map_err(|_| GuestBootstrapError::InvalidServiceDiscovery)?
            .pop_if_empty()
            .push("room")
            .push(&invitation.room_id)
            .push("preconnect");

        let payload = PreconnectRequest {
            password: &invitation.password,
            jazz_next_migration: JazzNextMigration {
                b2b_base_room_support: true,
                demo_room_base_support: true,
                demo_room_version_support: 2,
                media_without_auto_subscribe_support: true,
                webinar_speaker_support: false,
                webinar_viewer_support: false,
                sdk_room_support: true,
                sberclass_room_support: false,
            },
        };

        let resp = self
            .client
            .post(preconnect_url)
            .header(header::ACCEPT, "application/json")
            .header(header::CONTENT_TYPE, "application/json")
            .header(header::USER_AGENT, USER_AGENT)
            .json(&payload)
            .send()
            .await
            .map_err(|e| GuestBootstrapError::Transport(e.to_string()))?;

        if !resp.status().is_success() {
            return Err(GuestBootstrapError::HttpStatus(resp.status().as_u16()));
        }
        let body = resp
            .bytes()
            .await
            .map_err(|e| GuestBootstrapError::Transport(e.to_string()))?;
        Self::parse_preconnect_response(&body, invitation, server_url, participant_name)
    }

    /// Opens the TLS WebSocket upgrade to `connectorUrl` and cleanly closes it without publishing media.
    pub async fn verify_connector_handshake(
        &self,
        prepared: &GuestPreparedRoom,
    ) -> Result<(), GuestBootstrapError> {
        let mut req = prepared
            .connector_url
            .as_str()
            .into_client_request()
            .map_err(|e| GuestBootstrapError::WebSocket(e.to_string()))?;
        req.headers_mut().insert(
            header::USER_AGENT,
            header::HeaderValue::from_static(USER_AGENT),
        );

        #[cfg(not(target_os = "windows"))]
        let connect_fut = {
            let connector =
                tokio_tungstenite::Connector::Rustls(crate::tls::build_rustls_client_config());
            tokio_tungstenite::connect_async_tls_with_config(req, None, false, Some(connector))
        };
        #[cfg(target_os = "windows")]
        let connect_fut = tokio_tungstenite::connect_async(req);

        let (mut ws, _resp) = tokio::time::timeout(Duration::from_secs(12), connect_fut)
            .await
            .map_err(|_| GuestBootstrapError::WebSocket("handshake timed out".into()))?
            .map_err(|e| GuestBootstrapError::WebSocket(e.to_string()))?;
        let _ = ws.close(None).await;
        Ok(())
    }
}

fn validate_https_service_url(raw: &str) -> Option<Url> {
    let url = Url::parse(raw.trim()).ok()?;
    if !url.scheme().eq_ignore_ascii_case("https")
        || url.host_str().map_or(true, |h| h.is_empty())
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return None;
    }
    Some(url)
}

fn validate_wss_connector_url(raw: &str) -> Option<Url> {
    let url = Url::parse(raw.trim()).ok()?;
    if !url.scheme().eq_ignore_ascii_case("wss")
        || url.host_str().map_or(true, |h| h.is_empty())
        || !url.username().is_empty()
        || url.password().is_some()
        || url.fragment().is_some()
    {
        return None;
    }
    Some(url)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_salutejazz_discovery_and_preconnect_response() {
        let disc = br#"{
          "jazz": {
            "serverUrl": "https://bk.salutejazz.ru"
          },
          "s2b": {
            "apiPrefix": "https://salutejazz.ru/api/plat/"
          }
        }"#;
        let server = GuestBootstrapService::parse_discovered_server_url(disc).unwrap();
        assert_eq!(server.as_str(), "https://bk.salutejazz.ru/");

        let inv = GuestInvitation::parse(
            "https://salutejazz.ru/auxdzr?psw=OEoIVQcWFBkHWg9DWAIDCghQEg",
        )
        .unwrap();
        assert_eq!(inv.room_id, "auxdzr");
        assert_eq!(inv.password.len(), 8);

        let pre = br#"{
          "connectorUrl": "wss://ws.salutejazz.ru/connector",
          "roomTitle": "Demo Meeting",
          "roomType": "MEETING"
        }"#;
        let prepared =
            GuestBootstrapService::parse_preconnect_response(pre, &inv, server, "LinuxBot")
                .unwrap();
        assert_eq!(
            prepared.connector_url.as_str(),
            "wss://ws.salutejazz.ru/connector"
        );
        assert_eq!(prepared.room_title.as_deref(), Some("Demo Meeting"));
        assert_eq!(prepared.room_type.as_deref(), Some("MEETING"));
    }

    #[test]
    fn rejects_non_wss_connector_or_insecure_discovery() {
        assert!(GuestBootstrapService::parse_discovered_server_url(
            br#"{"jazz":{"serverUrl":"http://bk.salutejazz.ru"}}"#
        )
        .is_err());

        let inv = GuestInvitation::parse("https://salutejazz.ru/auxdzr").unwrap();
        let srv = Url::parse("https://bk.salutejazz.ru").unwrap();
        assert!(matches!(
            GuestBootstrapService::parse_preconnect_response(
                br#"{"roomTitle":"legacy"}"#,
                &inv,
                srv.clone(),
                "Bot"
            ),
            Err(GuestBootstrapError::UnsupportedLegacyRoom)
        ));
        assert!(matches!(
            GuestBootstrapService::parse_preconnect_response(
                br#"{"connectorUrl":"ws://ws.salutejazz.ru/connector"}"#,
                &inv,
                srv,
                "Bot"
            ),
            Err(GuestBootstrapError::InvalidPreconnect(_))
        ));
    }
}
