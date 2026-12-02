use crate::events::{ChatMessageEvent, LiveParticipantInfo, ReactionEvent};
use crate::jitsi_bootstrap::JitsiPreparedRoom;
use crate::tls::build_http_client;
use futures_util::{SinkExt, StreamExt};
use reqwest::{header, Client};
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::Message as WsMessage;
use url::Url;
use uuid::Uuid;

// MARK: - Lightweight XML Node & Parser

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct XmlNode {
    pub name: String,
    pub attrs: Vec<(String, String)>,
    pub children: Vec<XmlNode>,
    pub text: String,
}

impl XmlNode {
    pub fn new(name: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            attrs: Vec::new(),
            children: Vec::new(),
            text: String::new(),
        }
    }

    pub fn attr(mut self, k: impl Into<String>, v: impl Into<String>) -> Self {
        self.attrs.push((k.into(), v.into()));
        self
    }

    pub fn child(mut self, c: XmlNode) -> Self {
        self.children.push(c);
        self
    }

    pub fn text(mut self, t: impl Into<String>) -> Self {
        self.text = t.into();
        self
    }

    pub fn local_name(&self) -> &str {
        self.name
            .rsplit_once(':')
            .map(|(_, l)| l)
            .unwrap_or(&self.name)
    }

    pub fn get_attr(&self, k: &str) -> Option<&str> {
        self.attrs
            .iter()
            .find(|(ak, _)| ak == k)
            .map(|(_, av)| av.as_str())
    }

    pub fn first_child(&self, local: &str) -> Option<&XmlNode> {
        self.children.iter().find(|c| c.local_name() == local)
    }

    pub fn to_xml(&self) -> String {
        let mut out = format!("<{}", self.name);
        for (k, v) in &self.attrs {
            out.push(' ');
            out.push_str(k);
            out.push_str("='");
            out.push_str(&escape_xml(v));
            out.push('\'');
        }
        if self.children.is_empty() && self.text.is_empty() {
            out.push_str("/>");
            return out;
        }
        out.push('>');
        if !self.text.is_empty() {
            out.push_str(&escape_xml(&self.text));
        }
        for c in &self.children {
            out.push_str(&c.to_xml());
        }
        out.push_str("</");
        out.push_str(&self.name);
        out.push('>');
        out
    }
}

fn escape_xml(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '\'' => out.push_str("&apos;"),
            '"' => out.push_str("&quot;"),
            _ => out.push(c),
        }
    }
    out
}

fn unescape_xml(s: &str) -> String {
    s.replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&apos;", "'")
        .replace("&quot;", "\"")
        .replace("&amp;", "&")
}

pub fn parse_xml(input: &str) -> Option<XmlNode> {
    let mut rest = input.trim();
    if let Some(idx) = rest.find("?>") {
        if rest.starts_with("<?") {
            rest = rest[idx + 2..].trim();
        }
    }
    let mut stack: Vec<XmlNode> = Vec::new();
    let mut root: Option<XmlNode> = None;
    let bytes = rest.as_bytes();
    let mut i = 0;

    while i < bytes.len() {
        if bytes[i] == b'<' {
            if rest[i..].starts_with("<!--") {
                if let Some(end) = rest[i + 4..].find("-->") {
                    i += 4 + end + 3;
                    continue;
                }
                return None;
            }
            if rest[i..].starts_with("</") {
                let end = rest[i + 2..].find('>')?;
                let finished = stack.pop()?;
                if let Some(parent) = stack.last_mut() {
                    parent.children.push(finished);
                } else {
                    root = Some(finished);
                    break;
                }
                i += 2 + end + 1;
                continue;
            }
            let tag_end = find_tag_end(&rest[i + 1..])?;
            let inside = rest[i + 1..i + 1 + tag_end].trim();
            let self_closing = inside.ends_with('/');
            let body = if self_closing {
                inside[..inside.len() - 1].trim_end()
            } else {
                inside
            };
            let node = parse_start_tag(body)?;
            if self_closing {
                if let Some(parent) = stack.last_mut() {
                    parent.children.push(node);
                } else {
                    root = Some(node);
                    break;
                }
            } else {
                stack.push(node);
            }
            i += 1 + tag_end + 1;
        } else {
            let next_tag = rest[i..].find('<').map(|o| i + o).unwrap_or(bytes.len());
            if let Some(top) = stack.last_mut() {
                top.text.push_str(&unescape_xml(&rest[i..next_tag]));
            }
            i = next_tag;
        }
    }
    root
}

fn find_tag_end(s: &str) -> Option<usize> {
    let mut quote: Option<u8> = None;
    for (idx, b) in s.bytes().enumerate() {
        if let Some(q) = quote {
            if b == q {
                quote = None;
            }
        } else if b == b'\'' || b == b'"' {
            quote = Some(b);
        } else if b == b'>' {
            return Some(idx);
        }
    }
    None
}

fn parse_start_tag(s: &str) -> Option<XmlNode> {
    let s = s.trim();
    let name_end = s
        .find(|c: char| c.is_whitespace())
        .unwrap_or(s.len());
    let name = &s[..name_end];
    if name.is_empty() {
        return None;
    }
    let mut node = XmlNode::new(name);
    let mut rest = s[name_end..].trim_start();
    while !rest.is_empty() {
        let eq = rest.find('=')?;
        let key = rest[..eq].trim();
        rest = rest[eq + 1..].trim_start();
        let quote = rest.chars().next()?;
        if quote != '\'' && quote != '"' {
            return None;
        }
        rest = &rest[1..];
        let val_end = rest.find(quote)?;
        let val = unescape_xml(&rest[..val_end]);
        node.attrs.push((key.to_string(), val));
        rest = rest[val_end + 1..].trim_start();
    }
    Some(node)
}

// MARK: - Live Jitsi XMPP Session (WebSocket + BOSH fallback)

fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

fn room_url(base: &Url, muc_room: &str, jwt: Option<&str>) -> Url {
    let mut u = base.clone();
    {
        let mut qp = u.query_pairs_mut();
        qp.append_pair("room", muc_room);
        if let Some(tok) = jwt.filter(|t| !t.is_empty()) {
            qp.append_pair("token", tok);
        }
    }
    u
}

fn build_muc_presence(
    full_jid: &str,
    occupant_jid: &str,
    display_name: &str,
    mic_on: bool,
    password: Option<&str>,
) -> XmlNode {
    let mut muc = XmlNode::new("x").attr("xmlns", "http://jabber.org/protocol/muc");
    if let Some(pw) = password.filter(|p| !p.is_empty()) {
        muc = muc.child(XmlNode::new("password").text(pw));
    }
    XmlNode::new("presence")
        .attr("from", full_jid)
        .attr("to", occupant_jid)
        .child(muc)
        .child(
            XmlNode::new("nick")
                .attr("xmlns", "http://jabber.org/protocol/nick")
                .text(display_name),
        )
        .child(XmlNode::new("audiomuted").text(if mic_on { "false" } else { "true" }))
        .child(XmlNode::new("videomuted").text("true"))
}

#[derive(Debug, Clone)]
struct RosterEntry {
    id: String,
    name: String,
    has_video: bool,
    is_sharing: bool,
}

enum OutgoingCommand {
    SendStanza(XmlNode),
    SendIQ(XmlNode, oneshot::Sender<Result<XmlNode, String>>),
    Disconnect,
}

pub struct JitsiLiveSession {
    prepared: JitsiPreparedRoom,
    full_jid: String,
    occupant_jid: String,
    mic_enabled: Arc<AtomicBool>,
    connected: Arc<AtomicBool>,
    lobby: Arc<AtomicBool>,
    roster: Arc<Mutex<HashMap<String, RosterEntry>>>,
    chat_queue: Arc<Mutex<VecDeque<ChatMessageEvent>>>,
    reaction_queue: Arc<Mutex<VecDeque<ReactionEvent>>>,
    cmd_tx: mpsc::UnboundedSender<OutgoingCommand>,
    worker_task: Mutex<Option<JoinHandle<()>>>,
}

impl std::fmt::Debug for JitsiLiveSession {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("JitsiLiveSession")
            .field("full_jid", &self.full_jid)
            .field("muc_room_jid", &self.prepared.muc_room_jid)
            .finish()
    }
}

impl JitsiLiveSession {
    pub async fn connect(prepared: JitsiPreparedRoom) -> Result<Arc<Self>, String> {
        if let Some(ws_url) = &prepared.config.websocket_url {
            if !prepared.config.prefer_bosh || prepared.config.bosh_url.is_none() {
                match Self::connect_ws(prepared.clone(), ws_url.clone()).await {
                    Ok(sess) => return Ok(sess),
                    Err(ws_err) => {
                        if let Some(bosh_url) = prepared.config.bosh_url.clone() {
                            return Self::connect_bosh(prepared, bosh_url)
                                .await
                                .map_err(|b_err| format!("WS: {ws_err}; BOSH: {b_err}"));
                        }
                        return Err(ws_err);
                    }
                }
            }
        }
        if let Some(bosh_url) = prepared.config.bosh_url.clone() {
            return Self::connect_bosh(prepared, bosh_url).await;
        }
        Err("Jitsi config has neither WebSocket nor BOSH endpoint".into())
    }

    async fn connect_ws(prepared: JitsiPreparedRoom, ws_url: Url) -> Result<Arc<Self>, String> {
        let target_url = room_url(
            &ws_url,
            &prepared.target.muc_room_name(),
            prepared.target.jwt.as_deref(),
        );
        let mut req = target_url
            .as_str()
            .into_client_request()
            .map_err(|e| format!("Invalid Jitsi WS URL: {e}"))?;
        req.headers_mut().insert(
            "Sec-WebSocket-Protocol",
            header::HeaderValue::from_static("xmpp"),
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
            .map_err(|_| "Jitsi XMPP WebSocket handshake timed out".to_string())?
            .map_err(|e| format!("Jitsi XMPP WebSocket error: {e}"))?;

        let open = XmlNode::new("open")
            .attr("xmlns", "urn:ietf:params:xml:ns:xmpp-framing")
            .attr("to", &prepared.xmpp_domain)
            .attr("version", "1.0");
        ws.send(WsMessage::Text(open.to_xml().into()))
            .await
            .map_err(|e| e.to_string())?;

        // Wait for stream:features
        let _features1 = ws_read_matching(&mut ws, |n| n.local_name() == "features").await?;
        let auth = XmlNode::new("auth")
            .attr("xmlns", "urn:ietf:params:xml:ns:xmpp-sasl")
            .attr("mechanism", "ANONYMOUS");
        ws.send(WsMessage::Text(auth.to_xml().into()))
            .await
            .map_err(|e| e.to_string())?;

        let auth_reply =
            ws_read_matching(&mut ws, |n| n.local_name() == "success" || n.local_name() == "failure")
                .await?;
        if auth_reply.local_name() != "success" {
            return Err("Jitsi server requires authenticated sign-in".into());
        }

        // Restart stream
        ws.send(WsMessage::Text(open.to_xml().into()))
            .await
            .map_err(|e| e.to_string())?;
        let _features2 = ws_read_matching(&mut ws, |n| n.local_name() == "features").await?;

        // Resource bind
        let bind_id = format!("bind-{}", &Uuid::new_v4().simple().to_string()[..8]);
        let bind_iq = XmlNode::new("iq")
            .attr("type", "set")
            .attr("id", &bind_id)
            .child(
                XmlNode::new("bind")
                    .attr("xmlns", "urn:ietf:params:xml:ns:xmpp-bind")
                    .child(XmlNode::new("resource").text(&prepared.endpoint_id)),
            );
        ws.send(WsMessage::Text(bind_iq.to_xml().into()))
            .await
            .map_err(|e| e.to_string())?;
        let bind_reply = ws_read_matching(&mut ws, |n| {
            n.local_name() == "iq" && n.get_attr("id") == Some(&bind_id)
        })
        .await?;
        let full_jid = bind_reply
            .first_child("bind")
            .and_then(|b| b.first_child("jid"))
            .map(|j| j.text.trim().to_string())
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "Jitsi bind response missing JID".to_string())?;

        let occupant_jid = format!("{}/{}", prepared.muc_room_jid, prepared.endpoint_id);
        let (cmd_tx, mut cmd_rx) = mpsc::unbounded_channel::<OutgoingCommand>();
        let mic_enabled = Arc::new(AtomicBool::new(false));
        let connected = Arc::new(AtomicBool::new(true));
        let lobby = Arc::new(AtomicBool::new(false));
        let roster = Arc::new(Mutex::new(HashMap::new()));
        let chat_queue = Arc::new(Mutex::new(VecDeque::new()));
        let reaction_queue = Arc::new(Mutex::new(VecDeque::new()));

        let sess = Arc::new(Self {
            prepared: prepared.clone(),
            full_jid: full_jid.clone(),
            occupant_jid: occupant_jid.clone(),
            mic_enabled,
            connected: Arc::clone(&connected),
            lobby: Arc::clone(&lobby),
            roster: Arc::clone(&roster),
            chat_queue: Arc::clone(&chat_queue),
            reaction_queue: Arc::clone(&reaction_queue),
            cmd_tx: cmd_tx.clone(),
            worker_task: Mutex::new(None),
        });

        let sess_bg = Arc::clone(&sess);
        let worker = tokio::spawn(async move {
            let mut pending_iqs: HashMap<String, oneshot::Sender<Result<XmlNode, String>>> =
                HashMap::new();
            let mut ping_interval = tokio::time::interval(Duration::from_secs(20));
            ping_interval.tick().await;

            loop {
                tokio::select! {
                    Some(cmd) = cmd_rx.recv() => {
                        match cmd {
                            OutgoingCommand::SendStanza(stanza) => {
                                if ws.send(WsMessage::Text(stanza.to_xml().into())).await.is_err() {
                                    break;
                                }
                            }
                            OutgoingCommand::SendIQ(iq, tx) => {
                                if let Some(id) = iq.get_attr("id") {
                                    pending_iqs.insert(id.to_string(), tx);
                                }
                                if ws.send(WsMessage::Text(iq.to_xml().into())).await.is_err() {
                                    break;
                                }
                            }
                            OutgoingCommand::Disconnect => {
                                let unavail = XmlNode::new("presence")
                                    .attr("from", &sess_bg.full_jid)
                                    .attr("to", &sess_bg.occupant_jid)
                                    .attr("type", "unavailable");
                                let _ = ws.send(WsMessage::Text(unavail.to_xml().into())).await;
                                let close = XmlNode::new("close")
                                    .attr("xmlns", "urn:ietf:params:xml:ns:xmpp-framing");
                                let _ = ws.send(WsMessage::Text(close.to_xml().into())).await;
                                let _ = ws.close(None).await;
                                break;
                            }
                        }
                    }
                    msg = ws.next() => {
                        match msg {
                            Some(Ok(WsMessage::Text(txt))) => {
                                if let Some(node) = parse_xml(&txt) {
                                    if node.local_name() == "close" {
                                        break;
                                    }
                                    if let Some(reply) = sess_bg.handle_incoming_stanza(node, &mut pending_iqs) {
                                        if ws.send(WsMessage::Text(reply.to_xml().into())).await.is_err() {
                                            break;
                                        }
                                    }
                                }
                            }
                            Some(Ok(WsMessage::Close(_))) | Some(Err(_)) | None => break,
                            _ => {}
                        }
                    }
                    _ = ping_interval.tick() => {
                        let ping = XmlNode::new("iq")
                            .attr("from", &sess_bg.full_jid)
                            .attr("to", &sess_bg.prepared.xmpp_domain)
                            .attr("type", "get")
                            .attr("id", format!("ping-{}", &Uuid::new_v4().simple().to_string()[..6]))
                            .child(XmlNode::new("ping").attr("xmlns", "urn:xmpp:ping"));
                        if ws.send(WsMessage::Text(ping.to_xml().into())).await.is_err() {
                            break;
                        }
                    }
                }
            }
            sess_bg.connected.store(false, Ordering::Release);
            for (_, tx) in pending_iqs {
                let _ = tx.send(Err("Jitsi signaling disconnected".into()));
            }
        });
        *sess.worker_task.lock().unwrap() = Some(worker);

        sess.finish_conference_join().await?;
        Ok(sess)
    }

    async fn connect_bosh(prepared: JitsiPreparedRoom, bosh_url: Url) -> Result<Arc<Self>, String> {
        let client = build_http_client(Duration::from_secs(70)).map_err(|e| e.to_string())?;
        let endpoint = room_url(
            &bosh_url,
            &prepared.target.muc_room_name(),
            prepared.target.jwt.as_deref(),
        );
        let rid = Arc::new(AtomicU64::new(100_000_000));

        let open = XmlNode::new("body")
            .attr("rid", rid.fetch_add(1, Ordering::AcqRel).to_string())
            .attr("xmlns", "http://jabber.org/protocol/httpbind")
            .attr("to", &prepared.xmpp_domain)
            .attr("xml:lang", "en")
            .attr("wait", "60")
            .attr("hold", "1")
            .attr("ver", "1.6")
            .attr("xmpp:version", "1.0")
            .attr("xmlns:xmpp", "urn:xmpp:xbosh");

        let open_reply = bosh_post(&client, &endpoint, &open).await?;
        let sid = open_reply
            .get_attr("sid")
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "BOSH session reply missing sid".to_string())?
            .to_string();

        let auth = XmlNode::new("auth")
            .attr("xmlns", "urn:ietf:params:xml:ns:xmpp-sasl")
            .attr("mechanism", "ANONYMOUS");
        let auth_body = bosh_wrap(&sid, &rid, vec![auth]);
        let auth_reply = bosh_post(&client, &endpoint, &auth_body).await?;
        let auth_ok = auth_reply
            .children
            .iter()
            .any(|c| c.local_name() == "success");
        if !auth_ok {
            return Err("Jitsi BOSH server requires authenticated sign-in".into());
        }

        let restart = XmlNode::new("body")
            .attr("rid", rid.fetch_add(1, Ordering::AcqRel).to_string())
            .attr("sid", &sid)
            .attr("xmlns", "http://jabber.org/protocol/httpbind")
            .attr("to", &prepared.xmpp_domain)
            .attr("xml:lang", "en")
            .attr("xmpp:restart", "true")
            .attr("xmlns:xmpp", "urn:xmpp:xbosh");
        let _ = bosh_post(&client, &endpoint, &restart).await?;

        let bind_id = format!("bind-{}", &Uuid::new_v4().simple().to_string()[..8]);
        let bind_iq = XmlNode::new("iq")
            .attr("type", "set")
            .attr("id", &bind_id)
            .child(
                XmlNode::new("bind")
                    .attr("xmlns", "urn:ietf:params:xml:ns:xmpp-bind")
                    .child(XmlNode::new("resource").text(&prepared.endpoint_id)),
            );
        let bind_reply = bosh_post(&client, &endpoint, &bosh_wrap(&sid, &rid, vec![bind_iq])).await?;
        let full_jid = bind_reply
            .first_child("iq")
            .and_then(|iq| iq.first_child("bind"))
            .and_then(|b| b.first_child("jid"))
            .map(|j| j.text.trim().to_string())
            .filter(|s| !s.is_empty())
            .ok_or_else(|| "Jitsi BOSH bind response missing JID".to_string())?;

        let occupant_jid = format!("{}/{}", prepared.muc_room_jid, prepared.endpoint_id);
        let (cmd_tx, mut cmd_rx) = mpsc::unbounded_channel::<OutgoingCommand>();
        let sess = Arc::new(Self {
            prepared: prepared.clone(),
            full_jid,
            occupant_jid,
            mic_enabled: Arc::new(AtomicBool::new(false)),
            connected: Arc::new(AtomicBool::new(true)),
            lobby: Arc::new(AtomicBool::new(false)),
            roster: Arc::new(Mutex::new(HashMap::new())),
            chat_queue: Arc::new(Mutex::new(VecDeque::new())),
            reaction_queue: Arc::new(Mutex::new(VecDeque::new())),
            cmd_tx: cmd_tx.clone(),
            worker_task: Mutex::new(None),
        });

        let sess_bg = Arc::clone(&sess);
        let worker = tokio::spawn(async move {
            let mut pending_iqs: HashMap<String, oneshot::Sender<Result<XmlNode, String>>> =
                HashMap::new();
            loop {
                let mut batch = Vec::new();
                let mut disconnect = false;
                while let Ok(cmd) = cmd_rx.try_recv() {
                    match cmd {
                        OutgoingCommand::SendStanza(s) => batch.push(s),
                        OutgoingCommand::SendIQ(iq, tx) => {
                            if let Some(id) = iq.get_attr("id") {
                                pending_iqs.insert(id.to_string(), tx);
                            }
                            batch.push(iq);
                        }
                        OutgoingCommand::Disconnect => {
                            disconnect = true;
                            break;
                        }
                    }
                }
                if disconnect {
                    let unavail = XmlNode::new("presence")
                        .attr("from", &sess_bg.full_jid)
                        .attr("to", &sess_bg.occupant_jid)
                        .attr("type", "unavailable");
                    let term = XmlNode::new("body")
                        .attr("rid", rid.fetch_add(1, Ordering::AcqRel).to_string())
                        .attr("sid", &sid)
                        .attr("type", "terminate")
                        .attr("xmlns", "http://jabber.org/protocol/httpbind")
                        .child(unavail);
                    let _ = bosh_post(&client, &endpoint, &term).await;
                    break;
                }

                let body = bosh_wrap(&sid, &rid, batch);
                tokio::select! {
                    res = bosh_post(&client, &endpoint, &body) => {
                        match res {
                            Ok(reply) => {
                                if reply.get_attr("type") == Some("terminate") {
                                    break;
                                }
                                for child in reply.children {
                                    if let Some(out) = sess_bg.handle_incoming_stanza(child, &mut pending_iqs) {
                                        let _ = sess_bg.cmd_tx.send(OutgoingCommand::SendStanza(out));
                                    }
                                }
                            }
                            Err(_) => break,
                        }
                    }
                    Some(cmd) = cmd_rx.recv() => {
                        let mut immediate = Vec::new();
                        let mut stop = false;
                        match cmd {
                            OutgoingCommand::SendStanza(s) => immediate.push(s),
                            OutgoingCommand::SendIQ(iq, tx) => {
                                if let Some(id) = iq.get_attr("id") {
                                    pending_iqs.insert(id.to_string(), tx);
                                }
                                immediate.push(iq);
                            }
                            OutgoingCommand::Disconnect => stop = true,
                        }
                        if stop {
                            let term = XmlNode::new("body")
                                .attr("rid", rid.fetch_add(1, Ordering::AcqRel).to_string())
                                .attr("sid", &sid)
                                .attr("type", "terminate")
                                .attr("xmlns", "http://jabber.org/protocol/httpbind");
                            let _ = bosh_post(&client, &endpoint, &term).await;
                            break;
                        }
                        if !immediate.is_empty() {
                            if let Ok(reply) = bosh_post(&client, &endpoint, &bosh_wrap(&sid, &rid, immediate)).await {
                                for child in reply.children {
                                    if let Some(out) = sess_bg.handle_incoming_stanza(child, &mut pending_iqs) {
                                        let _ = sess_bg.cmd_tx.send(OutgoingCommand::SendStanza(out));
                                    }
                                }
                            }
                        }
                    }
                }
            }
            sess_bg.connected.store(false, Ordering::Release);
            for (_, tx) in pending_iqs {
                let _ = tx.send(Err("Jitsi BOSH disconnected".into()));
            }
        });
        *sess.worker_task.lock().unwrap() = Some(worker);

        sess.finish_conference_join().await?;
        Ok(sess)
    }

    async fn finish_conference_join(&self) -> Result<(), String> {
        let mut conf = XmlNode::new("conference")
            .attr("xmlns", "http://jitsi.org/protocol/focus")
            .attr("room", &self.prepared.muc_room_jid)
            .attr("machine-uid", &self.prepared.endpoint_id)
            .child(
                XmlNode::new("property")
                    .attr("name", "startAudioMuted")
                    .attr("value", "false"),
            )
            .child(
                XmlNode::new("property")
                    .attr("name", "startVideoMuted")
                    .attr("value", "false"),
            );
        if let Some(pw) = &self.prepared.target.invitation_password {
            conf = conf.child(
                XmlNode::new("property")
                    .attr("name", "password")
                    .attr("value", pw),
            );
        }
        let iq = XmlNode::new("iq")
            .attr("from", &self.full_jid)
            .attr("to", &self.prepared.focus_jid)
            .attr("type", "set")
            .attr("id", format!("conf-{}", &Uuid::new_v4().simple().to_string()[..8]))
            .child(conf);

        let reply = self.send_iq(iq).await?;
        if reply.get_attr("type") == Some("error") {
            let not_auth = reply
                .first_child("error")
                .map(|e| e.first_child("not-authorized").is_some() || e.get_attr("code") == Some("401"))
                .unwrap_or(false);
            if not_auth {
                self.lobby.store(true, Ordering::Release);
                return Ok(());
            }
            return Err("Jicofo rejected conference allocation".into());
        }

        if let Some(c) = reply.first_child("conference") {
            if c.get_attr("ready") == Some("false") {
                self.lobby.store(true, Ordering::Release);
                return Ok(());
            }
        }

        let presence = build_muc_presence(
            &self.full_jid,
            &self.occupant_jid,
            &self.prepared.display_name,
            false,
            self.prepared.target.invitation_password.as_deref(),
        );
        self.cmd_tx
            .send(OutgoingCommand::SendStanza(presence))
            .map_err(|_| "Jitsi transport closed".to_string())?;
        Ok(())
    }

    async fn send_iq(&self, iq: XmlNode) -> Result<XmlNode, String> {
        let (tx, rx) = oneshot::channel();
        self.cmd_tx
            .send(OutgoingCommand::SendIQ(iq, tx))
            .map_err(|_| "Jitsi transport closed".to_string())?;
        tokio::time::timeout(Duration::from_secs(12), rx)
            .await
            .map_err(|_| "Jitsi IQ timed out".to_string())?
            .map_err(|_| "Jitsi IQ cancelled".to_string())?
    }

    fn handle_incoming_stanza(
        &self,
        node: XmlNode,
        pending_iqs: &mut HashMap<String, oneshot::Sender<Result<XmlNode, String>>>,
    ) -> Option<XmlNode> {
        match node.local_name() {
            "iq" => {
                let id = node.get_attr("id").unwrap_or("");
                let stype = node.get_attr("type").unwrap_or("");
                if (stype == "result" || stype == "error") && !id.is_empty() {
                    if let Some(tx) = pending_iqs.remove(id) {
                        let _ = tx.send(Ok(node));
                        return None;
                    }
                }
                if stype == "get" && node.first_child("ping").is_some() {
                    let mut pong = XmlNode::new("iq").attr("type", "result").attr("id", id);
                    if let Some(from) = node.get_attr("from") {
                        pong = pong.attr("to", from);
                    }
                    pong = pong.attr("from", &self.full_jid);
                    return Some(pong);
                }
                if stype == "get" && node.first_child("query").is_some() {
                    let mut q = XmlNode::new("query").attr("xmlns", "http://jabber.org/protocol/disco#info");
                    for feat in [
                        "http://jabber.org/protocol/disco#info",
                        "urn:xmpp:jingle:1",
                        "urn:xmpp:jingle:apps:rtp:1",
                        "http://jitsi.org/unified-plan",
                        "http://jitsi.org/source-name",
                    ] {
                        q = q.child(XmlNode::new("feature").attr("var", feat));
                    }
                    let mut res = XmlNode::new("iq")
                        .attr("type", "result")
                        .attr("id", id)
                        .attr("from", &self.full_jid)
                        .child(q);
                    if let Some(from) = node.get_attr("from") {
                        res = res.attr("to", from);
                    }
                    return Some(res);
                }
                None
            }
            "presence" => {
                let from = node.get_attr("from").unwrap_or("");
                let prefix = format!("{}/", self.prepared.muc_room_jid);
                if let Some(occ) = from.strip_prefix(&prefix) {
                    if !occ.is_empty() && occ != "focus" && occ != self.prepared.endpoint_id {
                        let mut map = self.roster.lock().unwrap();
                        if node.get_attr("type") == Some("unavailable") {
                            map.remove(occ);
                        } else {
                            let entry = map.entry(occ.to_string()).or_insert_with(|| RosterEntry {
                                id: occ.to_string(),
                                name: occ.to_string(),
                                has_video: false,
                                is_sharing: false,
                            });
                            if let Some(nick) = node.first_child("nick").map(|n| n.text.trim()) {
                                if !nick.is_empty() {
                                    entry.name = nick.to_string();
                                }
                            }
                            let video_muted = node
                                .first_child("videomuted")
                                .map(|v| v.text.trim() != "false")
                                .unwrap_or(true);
                            let is_desktop = node
                                .first_child("videoType")
                                .map(|v| v.text.trim() == "desktop")
                                .unwrap_or(false);
                            entry.has_video = !video_muted && !is_desktop;
                            entry.is_sharing = !video_muted && is_desktop;
                        }
                    }
                }
                None
            }
            "message" => {
                let from = node.get_attr("from").unwrap_or("");
                let prefix = format!("{}/", self.prepared.muc_room_jid);
                if node.get_attr("type") == Some("groupchat") {
                    if let Some(sender_id) = from.strip_prefix(&prefix) {
                        if !sender_id.is_empty()
                            && sender_id != "focus"
                            && sender_id != self.prepared.endpoint_id
                        {
                            let sender_name = self
                                .roster
                                .lock()
                                .unwrap()
                                .get(sender_id)
                                .map(|r| r.name.clone())
                                .unwrap_or_else(|| sender_id.to_string());
                            if let Some(json_node) = node.first_child("json-message") {
                                if let Ok(val) =
                                    serde_json::from_str::<serde_json::Value>(&json_node.text)
                                {
                                    if val.get("type").and_then(|v| v.as_str()) == Some("reactions") {
                                        if let Some(arr) =
                                            val.get("reactions").and_then(|v| v.as_array())
                                        {
                                            let mut q = self.reaction_queue.lock().unwrap();
                                            for item in arr {
                                                if let Some(sym) = item.as_str() {
                                                    if q.len() >= 128 {
                                                        q.pop_front();
                                                    }
                                                    q.push_back(ReactionEvent {
                                                        sender_id: sender_id.to_string(),
                                                        sender_name: sender_name.clone(),
                                                        reaction: sym.to_string(),
                                                        timestamp_ms: now_ms(),
                                                    });
                                                }
                                            }
                                        }
                                    }
                                }
                                return None;
                            }
                            if let Some(body) = node.first_child("body").map(|b| b.text.trim()) {
                                if !body.is_empty() {
                                    let msg_id = node
                                        .get_attr("id")
                                        .filter(|s| !s.is_empty())
                                        .map(str::to_string)
                                        .unwrap_or_else(|| Uuid::new_v4().to_string());
                                    let mut q = self.chat_queue.lock().unwrap();
                                    if q.len() >= 500 {
                                        q.pop_front();
                                    }
                                    q.push_back(ChatMessageEvent {
                                        id: msg_id,
                                        sender_id: sender_id.to_string(),
                                        sender_name,
                                        text: body.to_string(),
                                        timestamp_ms: now_ms(),
                                    });
                                }
                            }
                        }
                    }
                }
                None
            }
            _ => None,
        }
    }

    pub fn is_connected(&self) -> bool {
        self.connected.load(Ordering::Acquire)
    }

    pub fn is_in_lobby(&self) -> bool {
        self.lobby.load(Ordering::Acquire)
    }

    pub fn set_microphone(&self, enabled: bool) -> bool {
        self.mic_enabled.store(enabled, Ordering::Release);
        let presence = build_muc_presence(
            &self.full_jid,
            &self.occupant_jid,
            &self.prepared.display_name,
            enabled,
            self.prepared.target.invitation_password.as_deref(),
        );
        let _ = self.cmd_tx.send(OutgoingCommand::SendStanza(presence));
        enabled
    }

    pub fn list_participants(&self) -> Vec<LiveParticipantInfo> {
        let mut list = vec![LiveParticipantInfo {
            id: self.prepared.endpoint_id.clone(),
            name: self.prepared.display_name.clone(),
            speaking: false,
            has_video: false,
            is_sharing: false,
        }];
        let guard = self.roster.lock().unwrap();
        let mut remote: Vec<LiveParticipantInfo> = guard
            .values()
            .map(|r| LiveParticipantInfo {
                id: r.id.clone(),
                name: r.name.clone(),
                speaking: false,
                has_video: r.has_video,
                is_sharing: r.is_sharing,
            })
            .collect();
        remote.sort_by(|a, b| a.id.cmp(&b.id));
        list.extend(remote);
        list
    }

    pub async fn send_chat_message(&self, text: &str) -> Result<ChatMessageEvent, String> {
        let id = Uuid::new_v4().to_string();
        let msg = XmlNode::new("message")
            .attr("from", &self.full_jid)
            .attr("to", &self.prepared.muc_room_jid)
            .attr("type", "groupchat")
            .attr("id", &id)
            .child(XmlNode::new("body").text(text));
        self.cmd_tx
            .send(OutgoingCommand::SendStanza(msg))
            .map_err(|_| "Jitsi transport closed".to_string())?;
        let event = ChatMessageEvent {
            id,
            sender_id: self.prepared.endpoint_id.clone(),
            sender_name: self.prepared.display_name.clone(),
            text: text.to_string(),
            timestamp_ms: now_ms(),
        };
        let mut q = self.chat_queue.lock().unwrap();
        if q.len() >= 500 {
            q.pop_front();
        }
        q.push_back(event.clone());
        Ok(event)
    }

    pub fn drain_chat_messages(&self) -> Vec<ChatMessageEvent> {
        self.chat_queue.lock().unwrap().drain(..).collect()
    }

    pub async fn send_reaction(&self, reaction: &str) -> Result<(), String> {
        let payload = serde_json::json!({
            "type": "reactions",
            "reactions": [reaction],
            "timestamp": now_ms(),
        })
        .to_string();
        let msg = XmlNode::new("message")
            .attr("from", &self.full_jid)
            .attr("to", &self.prepared.muc_room_jid)
            .attr("type", "groupchat")
            .attr("id", format!("react-{}", &Uuid::new_v4().simple().to_string()[..8]))
            .child(
                XmlNode::new("json-message")
                    .attr("xmlns", "http://jitsi.org/jitmeet")
                    .text(payload),
            );
        self.cmd_tx
            .send(OutgoingCommand::SendStanza(msg))
            .map_err(|_| "Jitsi transport closed".to_string())?;
        let mut q = self.reaction_queue.lock().unwrap();
        if q.len() >= 128 {
            q.pop_front();
        }
        q.push_back(ReactionEvent {
            sender_id: self.prepared.endpoint_id.clone(),
            sender_name: self.prepared.display_name.clone(),
            reaction: reaction.to_string(),
            timestamp_ms: now_ms(),
        });
        Ok(())
    }

    pub fn drain_reactions(&self) -> Vec<ReactionEvent> {
        self.reaction_queue.lock().unwrap().drain(..).collect()
    }

    pub async fn disconnect(&self) {
        self.connected.store(false, Ordering::Release);
        let _ = self.cmd_tx.send(OutgoingCommand::Disconnect);
        let handle = self.worker_task.lock().unwrap().take();
        if let Some(h) = handle {
            let _ = tokio::time::timeout(Duration::from_secs(2), h).await;
        }
    }
}

async fn ws_read_matching<S>(
    ws: &mut S,
    pred: impl Fn(&XmlNode) -> bool,
) -> Result<XmlNode, String>
where
    S: futures_util::Stream<Item = Result<WsMessage, tokio_tungstenite::tungstenite::Error>> + Unpin,
{
    let deadline = tokio::time::Instant::now() + Duration::from_secs(12);
    loop {
        let msg = tokio::time::timeout_at(deadline, ws.next())
            .await
            .map_err(|_| "Jitsi XMPP handshake timed out".to_string())?
            .ok_or_else(|| "Jitsi XMPP stream closed during handshake".to_string())?
            .map_err(|e| format!("Jitsi XMPP read error: {e}"))?;
        if let WsMessage::Text(txt) = msg {
            if let Some(node) = parse_xml(&txt) {
                if pred(&node) {
                    return Ok(node);
                }
            }
        }
    }
}

fn bosh_wrap(sid: &str, rid: &AtomicU64, children: Vec<XmlNode>) -> XmlNode {
    let mut body = XmlNode::new("body")
        .attr("rid", rid.fetch_add(1, Ordering::AcqRel).to_string())
        .attr("sid", sid)
        .attr("xmlns", "http://jabber.org/protocol/httpbind");
    body.children = children;
    body
}

async fn bosh_post(client: &Client, url: &Url, body: &XmlNode) -> Result<XmlNode, String> {
    let resp = client
        .post(url.clone())
        .header(header::CONTENT_TYPE, "text/xml; charset=utf-8")
        .body(body.to_xml())
        .send()
        .await
        .map_err(|e| format!("BOSH HTTP error: {e}"))?;
    if !resp.status().is_success() {
        return Err(format!("BOSH returned HTTP {}", resp.status()));
    }
    let text = resp.text().await.map_err(|e| e.to_string())?;
    parse_xml(&text).ok_or_else(|| "Invalid XML in BOSH response".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::jitsi_bootstrap::JitsiBootstrapService;
    use rocknroll_domain::JitsiTarget;

    #[test]
    fn xml_roundtrip_escapes_and_parses_stanzas() {
        let node = XmlNode::new("message")
            .attr("type", "groupchat")
            .attr("to", "dk5@conference.jitsi.speechpro.com")
            .child(XmlNode::new("body").text("Hello <rock> & 'roll'"));
        let xml = node.to_xml();
        let parsed = parse_xml(&xml).unwrap();
        assert_eq!(parsed.local_name(), "message");
        assert_eq!(parsed.get_attr("type"), Some("groupchat"));
        assert_eq!(
            parsed.first_child("body").map(|b| b.text.as_str()),
            Some("Hello <rock> & 'roll'")
        );
    }

    #[tokio::test]
    #[ignore = "hits live external Jitsi deployments (run with -- --ignored)"]
    async fn live_discover_and_connect_jitsi_endpoints() {
        let svc = JitsiBootstrapService::new();

        let kachat = JitsiTarget::parse("https://kachat.app/jitsi/test").unwrap();
        let kachat_cfg = svc.discover(&kachat).await.expect("kachat config.js");
        assert!(kachat_cfg.websocket_url.is_some());
        assert!(kachat_cfg.bosh_url.is_some());

        let speechpro = JitsiTarget::parse("https://jitsi.speechpro.com/DK5").unwrap();
        let speech_cfg = svc.discover(&speechpro).await.expect("speechpro config.js");
        assert_eq!(
            speech_cfg.anonymous_domain.as_deref(),
            Some("guest.jitsi.speechpro.com")
        );
        assert!(speech_cfg.bosh_url.is_some());

        let prepared = svc
            .prepare(&kachat, "Rust Live Verifier")
            .await
            .expect("prepare kachat");
        let sess = JitsiLiveSession::connect(prepared)
            .await
            .expect("connect kachat live");
        sess.send_chat_message("Hello from Rust Jitsi verifier")
            .await
            .expect("send chat");
        tokio::time::sleep(Duration::from_millis(300)).await;
        sess.disconnect().await;
    }
}
