use reqwest::{header, Client, StatusCode};
use rocknroll_domain::JamTarget;
use serde::Deserialize;
use std::time::Duration;
use thiserror::Error;
use url::Url;

fn format_error_chain(err: &dyn std::error::Error) -> String {
    let mut parts = vec![err.to_string()];
    let mut cur = err.source();
    while let Some(src) = cur {
        parts.push(src.to_string());
        cur = src.source();
    }
    parts.join(": ")
}

const MAX_JOIN_RESPONSE_BYTES: usize = 16_384;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct JamDetails {
    pub id: String,
    pub title: String,
    pub community: String,
    pub description: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct JamCredentials {
    pub server_url: String,
    pub participant_token: String,
    pub jam: JamDetails,
}

#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum JamServiceError {
    #[error("This jam needs a name of up to 60 characters without control characters. Edit your name and try again.")]
    InvalidName,
    #[error("This jam is busy. Wait a moment and try again.")]
    Busy,
    #[error("The jam service is temporarily unavailable. Try again shortly.")]
    Unavailable,
    #[error("This jam could not provide a secure connection.")]
    InvalidResponse,
    #[error("Network transport error while contacting jam service: {0}")]
    Transport(String),
}

#[derive(Clone)]
pub struct JamService {
    client: Client,
}

impl Default for JamService {
    fn default() -> Self {
        Self::new()
    }
}

impl JamService {
    pub fn new() -> Self {
        let client = Client::builder()
            .timeout(Duration::from_secs(12))
            .build()
            .expect("reqwest client builder should succeed");
        Self { client }
    }

    pub fn validate_credentials(
        target: &JamTarget,
        body: &[u8],
    ) -> Result<JamCredentials, JamServiceError> {
        if body.len() > MAX_JOIN_RESPONSE_BYTES {
            return Err(JamServiceError::InvalidResponse);
        }
        let creds: JamCredentials =
            serde_json::from_slice(body).map_err(|_| JamServiceError::InvalidResponse)?;

        let server = Url::parse(&creds.server_url).map_err(|_| JamServiceError::InvalidResponse)?;
        let expected_host = target
            .origin_url
            .host_str()
            .ok_or(JamServiceError::InvalidResponse)?;
        let actual_host = server.host_str().ok_or(JamServiceError::InvalidResponse)?;

        if !server.scheme().eq_ignore_ascii_case("wss")
            || !actual_host.eq_ignore_ascii_case(expected_host)
            || !server.username().is_empty()
            || server.password().is_some()
            || server.query().is_some()
            || server.fragment().is_some()
            || creds.jam.id != target.jam_id
            || !(16..=8_192).contains(&creds.participant_token.len())
        {
            return Err(JamServiceError::InvalidResponse);
        }

        Ok(creds)
    }

    pub(crate) fn map_join_status(status: StatusCode) -> Result<(), JamServiceError> {
        match status {
            StatusCode::BAD_REQUEST => Err(JamServiceError::InvalidName),
            StatusCode::TOO_MANY_REQUESTS => Err(JamServiceError::Busy),
            s if s.is_server_error() => Err(JamServiceError::Unavailable),
            StatusCode::OK => Ok(()),
            _ => Err(JamServiceError::InvalidResponse),
        }
    }

    pub async fn join(
        &self,
        target: &JamTarget,
        display_name: &str,
    ) -> Result<JamCredentials, JamServiceError> {
        let mut join_url = target.origin_url.clone();
        join_url.set_path(&format!("/api/jams/{}/join", target.jam_id));

        let payload = serde_json::json!({ "name": display_name });
        let mut response_opt = None;

        for attempt in 0..3 {
            let res = self
                .client
                .post(join_url.clone())
                .header(header::ACCEPT, "application/json")
                .header(header::CACHE_CONTROL, "no-store")
                .json(&payload)
                .send()
                .await;

            match res {
                Ok(resp) => {
                    response_opt = Some(resp);
                    break;
                }
                Err(err) if attempt < 2 && (err.is_timeout() || err.is_connect() || err.is_request()) => {
                    let delay_ms = if attempt == 0 { 400 } else { 1_200 };
                    tokio::time::sleep(Duration::from_millis(delay_ms)).await;
                }
                Err(err) => return Err(JamServiceError::Transport(format_error_chain(&err))),
            }
        }

        let resp = response_opt.ok_or(JamServiceError::InvalidResponse)?;
        Self::map_join_status(resp.status())?;

        let final_url = resp.url().clone();
        let expected_host = target
            .origin_url
            .host_str()
            .ok_or(JamServiceError::InvalidResponse)?;
        if !final_url.scheme().eq_ignore_ascii_case("https")
            || final_url
                .host_str()
                .map(|h| h.eq_ignore_ascii_case(expected_host))
                != Some(true)
        {
            return Err(JamServiceError::InvalidResponse);
        }

        if let Some(len) = resp.content_length() {
            if len as usize > MAX_JOIN_RESPONSE_BYTES {
                return Err(JamServiceError::InvalidResponse);
            }
        }
        let body = resp
            .bytes()
            .await
            .map_err(|err| JamServiceError::Transport(format_error_chain(&err)))?;
        Self::validate_credentials(target, &body)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn target() -> JamTarget {
        JamTarget::parse("https://rock.glowsoft.ru/jams/test").unwrap()
    }

    fn make_payload(server_url: &str, jam_id: &str, token: &str) -> Vec<u8> {
        serde_json::to_vec(&serde_json::json!({
            "server_url": server_url,
            "participant_token": token,
            "jam": {
                "id": jam_id,
                "title": "Test Jam",
                "community": "Rock'n'Roll",
                "description": "Stage 2 integration"
            }
        }))
        .unwrap()
    }

    #[test]
    fn validates_expected_credentials() {
        let tok = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.validtoken";
        let body = make_payload("wss://rock.glowsoft.ru:7880", "test", tok);
        let creds = JamService::validate_credentials(&target(), &body).unwrap();
        assert_eq!(creds.server_url, "wss://rock.glowsoft.ru:7880");
        assert_eq!(creds.participant_token, tok);
        assert_eq!(creds.jam.id, "test");
    }

    #[test]
    fn rejects_non_wss_or_cross_host_server_url() {
        let tok = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.validtoken";
        let ws = make_payload("ws://rock.glowsoft.ru", "test", tok);
        assert_eq!(
            JamService::validate_credentials(&target(), &ws),
            Err(JamServiceError::InvalidResponse)
        );

        let evil = make_payload("wss://evil.example.com", "test", tok);
        assert_eq!(
            JamService::validate_credentials(&target(), &evil),
            Err(JamServiceError::InvalidResponse)
        );
    }

    #[test]
    fn rejects_mismatched_jam_id_or_invalid_token_length() {
        let tok = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.validtoken";
        let wrong_id = make_payload("wss://rock.glowsoft.ru", "other", tok);
        assert_eq!(
            JamService::validate_credentials(&target(), &wrong_id),
            Err(JamServiceError::InvalidResponse)
        );

        let short_tok = make_payload("wss://rock.glowsoft.ru", "test", "short");
        assert_eq!(
            JamService::validate_credentials(&target(), &short_tok),
            Err(JamServiceError::InvalidResponse)
        );
    }

    #[test]
    fn maps_http_status_codes_and_error_chains() {
        assert_eq!(JamService::map_join_status(StatusCode::OK), Ok(()));
        assert_eq!(
            JamService::map_join_status(StatusCode::BAD_REQUEST),
            Err(JamServiceError::InvalidName)
        );
        assert_eq!(
            JamService::map_join_status(StatusCode::TOO_MANY_REQUESTS),
            Err(JamServiceError::Busy)
        );
        assert_eq!(
            JamService::map_join_status(StatusCode::SERVICE_UNAVAILABLE),
            Err(JamServiceError::Unavailable)
        );
        assert_eq!(
            JamService::map_join_status(StatusCode::METHOD_NOT_ALLOWED),
            Err(JamServiceError::InvalidResponse)
        );

        let err = JamServiceError::Transport("tls handshake failed".into());
        assert!(format_error_chain(&err).contains("tls handshake failed"));
    }
}
