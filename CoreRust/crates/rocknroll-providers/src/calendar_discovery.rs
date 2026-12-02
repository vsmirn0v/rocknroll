use crate::jitsi_bootstrap::JitsiBootstrapService;
use crate::tls::build_http_client;
use reqwest::{header, Client};
use rocknroll_domain::{
    extract_calendar_link_groups, JamTarget, JitsiTarget, JoinDestination, JoinTarget,
    MeetingEngineDetection, MeetingEngineEvidence, MeetingEngineKind, TelemostTarget,
    TrueConfTarget,
};
use serde::Deserialize;
use std::time::Duration;
use url::Url;

const PROBE_TIMEOUT: Duration = Duration::from_secs(4);
const USER_AGENT: &str = "RockNRoll/0.3.0";

/// Link-agnostic protocol detector that verifies which supported meeting engine
/// (Guest/SaluteJazz, Rock/LiveKit, Telemost, TrueConf, or Jitsi Meet) an arbitrary
/// HTTPS URL speaks by probing protocol endpoints concurrently.
#[derive(Clone)]
pub struct EngineDetector {
    client: Client,
    jitsi: JitsiBootstrapService,
}

impl Default for EngineDetector {
    fn default() -> Self {
        Self::new()
    }
}

impl EngineDetector {
    pub fn new() -> Self {
        let client = build_http_client(PROBE_TIMEOUT).expect("valid reqwest client");
        Self {
            client,
            jitsi: JitsiBootstrapService::new(),
        }
    }

    pub async fn detect(&self, url: &Url) -> MeetingEngineDetection {
        let raw = url.as_str();
        if TelemostTarget::parse(raw).is_ok() {
            return MeetingEngineDetection::Verified(MeetingEngineEvidence::Telemost);
        }
        let Ok(guest_target) = JoinTarget::parse(raw, None) else {
            return MeetingEngineDetection::Unknown;
        };
        let jam_target = JamTarget::parse_compatible_invitation(raw).ok();
        let trueconf_target = TrueConfTarget::parse(raw).ok();
        let jitsi_target = JitsiTarget::parse(raw).ok();

        let (guest_res, rock_res, tc_res, jitsi_res) = tokio::join!(
            self.probe_guest(&guest_target),
            self.probe_community(jam_target.as_ref()),
            self.probe_trueconf(trueconf_target.as_ref()),
            self.probe_jitsi(jitsi_target.as_ref()),
        );

        let proofs: Vec<MeetingEngineEvidence> = [guest_res, rock_res, tc_res, jitsi_res]
            .into_iter()
            .flatten()
            .collect();

        match proofs.len() {
            1 => MeetingEngineDetection::Verified(proofs.into_iter().next().unwrap()),
            2.. => MeetingEngineDetection::Ambiguous,
            _ => MeetingEngineDetection::Unknown,
        }
    }

    pub async fn resolve_destination(&self, url: &Url) -> Option<JoinDestination> {
        match self.detect(url).await {
            MeetingEngineDetection::Verified(MeetingEngineEvidence::Guest { .. }) => {
                JoinDestination::verified(url, MeetingEngineKind::Guest).ok()
            }
            MeetingEngineDetection::Verified(MeetingEngineEvidence::Community) => {
                JoinDestination::verified(url, MeetingEngineKind::Community).ok()
            }
            MeetingEngineDetection::Verified(MeetingEngineEvidence::Telemost) => {
                JoinDestination::verified(url, MeetingEngineKind::Telemost).ok()
            }
            MeetingEngineDetection::Verified(MeetingEngineEvidence::Trueconf) => {
                JoinDestination::verified(url, MeetingEngineKind::Trueconf).ok()
            }
            MeetingEngineDetection::Verified(MeetingEngineEvidence::Jitsi) => {
                JoinDestination::verified(url, MeetingEngineKind::Jitsi).ok()
            }
            MeetingEngineDetection::Ambiguous | MeetingEngineDetection::Unknown => None,
        }
    }

    /// Extracts candidate links agnostically from calendar fields (`EventUrl -> Location -> Notes -> Title`),
    /// verifies each link against supported engines, and returns the first unambiguous supported meeting destination.
    pub async fn resolve_calendar_event_invitation(
        &self,
        url: Option<&str>,
        location: Option<&str>,
        notes: Option<&str>,
        title: Option<&str>,
    ) -> Option<JoinDestination> {
        let groups = extract_calendar_link_groups(url, location, notes, title);
        for group in groups {
            let mut supported = Vec::new();
            let mut ambiguous = false;
            for candidate in group.links {
                match self.detect(&candidate).await {
                    MeetingEngineDetection::Verified(evidence) => {
                        let kind = match evidence {
                            MeetingEngineEvidence::Guest { .. } => MeetingEngineKind::Guest,
                            MeetingEngineEvidence::Community => MeetingEngineKind::Community,
                            MeetingEngineEvidence::Telemost => MeetingEngineKind::Telemost,
                            MeetingEngineEvidence::Trueconf => MeetingEngineKind::Trueconf,
                            MeetingEngineEvidence::Jitsi => MeetingEngineKind::Jitsi,
                        };
                        if let Ok(dest) = JoinDestination::verified(&candidate, kind) {
                            supported.push(dest);
                        }
                    }
                    MeetingEngineDetection::Ambiguous => {
                        ambiguous = true;
                    }
                    MeetingEngineDetection::Unknown => {}
                }
            }
            if ambiguous || supported.len() > 1 {
                return None;
            }
            if let Some(dest) = supported.into_iter().next() {
                return Some(dest);
            }
        }
        None
    }

    async fn probe_guest(&self, target: &JoinTarget) -> Option<MeetingEngineEvidence> {
        for service in ["jazz", "s2b"] {
            let mut url = target.origin_url.clone();
            url.set_path(&format!("/.well-known/{service}-services.json"));
            url.set_query(None);
            url.set_fragment(None);
            let Ok(resp) = self
                .client
                .get(url)
                .header(header::ACCEPT, "application/json")
                .header(header::USER_AGENT, USER_AGENT)
                .send()
                .await
            else {
                continue;
            };
            if !resp.status().is_success() {
                continue;
            }
            let Ok(val) = resp.json::<serde_json::Value>().await else {
                continue;
            };
            let endpoint = val
                .get(service)
                .and_then(|s| s.get("serverUrl").or_else(|| s.get("server_url")))
                .and_then(|v| v.as_str())
                .and_then(|s| Url::parse(s).ok())
                .filter(|u| u.scheme().eq_ignore_ascii_case("https"));
            if let Some(endpoint) = endpoint {
                return Some(MeetingEngineEvidence::Guest { endpoint });
            }
        }
        None
    }

    async fn probe_community(&self, target: Option<&JamTarget>) -> Option<MeetingEngineEvidence> {
        let target = target?;
        #[derive(Deserialize)]
        struct JamMeta {
            id: String,
            engine: String,
            join_protocol: String,
            title: String,
        }
        let mut url = target.origin_url.clone();
        url.set_path(&format!("/api/jams/{}", target.jam_id));
        url.set_query(None);
        url.set_fragment(None);
        let resp = self
            .client
            .get(url)
            .header(header::ACCEPT, "application/json")
            .header(header::USER_AGENT, USER_AGENT)
            .send()
            .await
            .ok()?;
        if !resp.status().is_success() {
            return None;
        }
        let meta: JamMeta = resp.json().await.ok()?;
        if meta.id == target.jam_id
            && meta.engine == "livekit"
            && meta.join_protocol == "rocknroll-v1"
            && !meta.title.trim().is_empty()
        {
            Some(MeetingEngineEvidence::Community)
        } else {
            None
        }
    }

    async fn probe_trueconf(&self, target: Option<&TrueConfTarget>) -> Option<MeetingEngineEvidence> {
        let target = target?;
        #[derive(Deserialize)]
        struct TcEnvelope {
            conference: Option<TcConf>,
        }
        #[derive(Deserialize)]
        struct TcConf {
            id: Option<String>,
            web_client_url: Option<String>,
            allow_guests: Option<bool>,
        }
        for api in ["/api/v4/conferences/", "/api/v3.3/conferences/"] {
            let mut url = target.origin_url.clone();
            url.set_path(&format!("{api}{}", target.room_id));
            url.set_query(None);
            url.set_fragment(None);
            let Ok(resp) = self
                .client
                .get(url)
                .header(header::ACCEPT, "application/json")
                .header(header::USER_AGENT, USER_AGENT)
                .send()
                .await
            else {
                continue;
            };
            if !resp.status().is_success() {
                continue;
            }
            let Ok(env) = resp.json::<TcEnvelope>().await else {
                continue;
            };
            if let Some(conf) = env.conference {
                let id_ok = conf.id.as_deref() == Some(target.room_id.as_str());
                let web_ok = conf
                    .web_client_url
                    .as_deref()
                    .and_then(|s| Url::parse(s).ok())
                    .is_some_and(|u| {
                        u.scheme().eq_ignore_ascii_case("https")
                            && u.host_str() == target.origin_url.host_str()
                    });
                if id_ok && web_ok && conf.allow_guests == Some(true) {
                    return Some(MeetingEngineEvidence::Trueconf);
                }
            }
        }
        None
    }

    async fn probe_jitsi(&self, target: Option<&JitsiTarget>) -> Option<MeetingEngineEvidence> {
        let target = target?;
        if self.jitsi.discover(target).await.is_ok() {
            Some(MeetingEngineEvidence::Jitsi)
        } else {
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn resolves_telemost_from_calendar_notes_agnostically() {
        let detector = EngineDetector::new();
        let resolved = detector
            .resolve_calendar_event_invitation(
                None,
                Some("https://telemost.yandex.ru/j/12345678901234"),
                Some("Slides: https://cdn.example.invalid/deck.pdf"),
                Some("Sync"),
            )
            .await;
        assert!(matches!(resolved, Some(JoinDestination::Telemost(_))));
    }

    #[tokio::test]
    #[ignore = "hits live external Jitsi deployments (run with -- --ignored)"]
    async fn live_calendar_resolves_jitsi_links_agnostically() {
        let detector = EngineDetector::new();
        let sp = detector
            .resolve_calendar_event_invitation(
                None,
                None,
                Some("Agenda: https://invalid.example.invalid/doc\nJoin: https://jitsi.speechpro.com/DK5"),
                Some("SpeechPro Jitsi Call"),
            )
            .await
            .expect("speechpro jitsi from notes");
        assert!(matches!(sp, JoinDestination::Jitsi(_)));
        assert_eq!(sp.engine_kind(), MeetingEngineKind::Jitsi);

        let kc = detector
            .resolve_calendar_event_invitation(
                None,
                Some("https://kachat.app/jitsi/test"),
                None,
                Some("Kachat Jitsi Call"),
            )
            .await
            .expect("kachat jitsi from location");
        assert!(matches!(kc, JoinDestination::Jitsi(_)));
        assert_eq!(kc.engine_kind(), MeetingEngineKind::Jitsi);
    }
}
