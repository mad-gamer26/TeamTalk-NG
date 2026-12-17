//! The relay for self-hosted Monitors (docs/design.md). It never sees
//! credentials, messages or notification texts: phones and Monitors talk
//! end-to-end encrypted through it, and it only passes their frames along
//! and delivers the sealed notifications Monitors hand it.
//!
//! - `POST /v2/monitors` `{name}`: a new self-hosted Monitor: `{monitor_id,
//!   token}`. Limited per network.
//! - `GET /v2/relay/monitor` (WebSocket, the Monitor's token): the
//!   Monitor's one connection. Frames as in `ng_relay::frame`.
//! - `POST /v2/relay/codes` (the Monitor's token): a pairing code's ID,
//!   for 10 minutes. `DELETE /v2/relay/codes/{id}`: ended early.
//! - `GET /v2/relay/app/{monitor_id}` and `GET /v2/relay/pair/{code_id}`
//!   (WebSockets, no token: what's inside is end-to-end encrypted): a phone
//!   reaching a Monitor.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{ConnectInfo, Path, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD as B64URL;
use futures_util::{SinkExt, StreamExt};
use ng_relay::frame::{Frame, Kind, MAX_FRAME};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::sync::mpsc;

use crate::api::{ApiError, ApiResult, App, client_address};
use ng_core::hub::{Hub, hash};
use ng_core::push::{PushJob, RateLimit};

/// How long a pairing code works.
pub const CODE_LIFETIME: Duration = Duration::from_secs(10 * 60);
/// Phones that may open a code (each try is a connection).
pub const CODE_OPENS: u32 = 3;
/// Phones connected to one Monitor at once.
pub const MAX_CHANNELS: usize = 50;
/// Pushes one Monitor may send in an hour.
pub const PUSHES_PER_HOUR: usize = 2000;
/// A notification's payload (APNs takes 4 KiB).
pub const MAX_PUSH_PAYLOAD: usize = 4096;
/// Frames waiting for a slow side before its connection is dropped.
const QUEUE: usize = 256;

/// A connected Monitor.
struct Link {
    /// Frames to send it.
    tx: mpsc::Sender<Frame>,
    /// Its phones' connections: frames' payloads to send them.
    channels: HashMap<u32, mpsc::Sender<Vec<u8>>>,
    next_channel: u32,
    /// Which connection this is (a newer one replaces it).
    generation: u64,
}

struct PairingCode {
    monitor: String,
    expires: Instant,
    opens: u32,
}

pub struct Relay {
    hub: Arc<Hub>,
    links: Mutex<HashMap<String, Link>>,
    codes: Mutex<HashMap<String, PairingCode>>,
    registrations: RateLimit,
    pushes: RateLimit,
    /// Phones' connections per network, an hour.
    connects: RateLimit,
    /// Which Monitor last pushed to a device token (to tell it when Apple
    /// or Google say the token is gone).
    token_owner: Mutex<HashMap<String, String>>,
    generation: Mutex<u64>,
}

/// An opened channel: its number, what the Monitor sends on it, and the
/// way to the Monitor.
type OpenChannel = (u32, mpsc::Receiver<Vec<u8>>, mpsc::Sender<Frame>);

impl Relay {
    pub fn new(hub: Arc<Hub>, registrations_per_hour: usize) -> Arc<Relay> {
        Arc::new(Relay {
            hub,
            links: Mutex::new(HashMap::new()),
            codes: Mutex::new(HashMap::new()),
            registrations: RateLimit::new(registrations_per_hour),
            pushes: RateLimit::new(PUSHES_PER_HOUR),
            connects: RateLimit::new(600),
            token_owner: Mutex::new(HashMap::new()),
            generation: Mutex::new(0),
        })
    }

    /// Apple or Google said a token is gone: tell the Monitor that used it.
    pub fn token_gone(&self, token: &str) {
        let Some(monitor) = self.token_owner.lock().unwrap().remove(token) else {
            return;
        };
        let tx = self.links.lock().unwrap().get(&monitor).map(|l| l.tx.clone());
        if let Some(tx) = tx {
            let _ = tx.try_send(Frame::new(Kind::Notice, 0, json!({ "gone": token }).to_string()));
        }
    }

    pub fn is_connected(&self, monitor: &str) -> bool {
        self.links.lock().unwrap().contains_key(monitor)
    }
}

pub fn routes() -> Router<App> {
    Router::new()
        .route("/v2/monitors", post(register))
        .route("/v2/relay/monitor", get(monitor_socket))
        .route("/v2/relay/codes", post(new_code))
        .route("/v2/relay/codes/{id}", axum::routing::delete(end_code))
        .route("/v2/relay/app/{monitor}", get(app_socket))
        .route("/v2/relay/pair/{code}", get(pair_socket))
}

#[derive(Deserialize)]
struct Register {
    #[serde(default)]
    name: String,
}

async fn register(
    State(app): State<App>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Json(r): Json<Register>,
) -> ApiResult<Json<Value>> {
    let relay = &app.relay;
    if !relay.registrations.allow(&client_address(peer, &headers)) {
        return Err(ApiError(
            StatusCode::TOO_MANY_REQUESTS,
            "Too many new Monitors from your network; try again later".into(),
        ));
    }
    let id = B64URL.encode(rand::random::<[u8; 12]>());
    let token = B64URL.encode(rand::random::<[u8; 32]>());
    let name: String = r.name.trim().chars().filter(|c| !c.is_control()).take(100).collect();
    let name = if name.is_empty() { "My Monitor".to_owned() } else { name };
    relay
        .hub
        .with_store(|s| s.add_relay_monitor(&id, &hash(&token), &name))?;
    tracing::info!(monitor = %id, "a self-hosted Monitor registered");
    Ok(Json(json!({ "monitor_id": id, "token": token, "name": name })))
}

/// The Monitor behind a request's token.
fn monitor_of(app: &App, headers: &HeaderMap) -> ApiResult<String> {
    let token = headers
        .get("authorization")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .map(str::trim)
        .filter(|t| !t.is_empty())
        .ok_or_else(|| {
            ApiError(
                StatusCode::UNAUTHORIZED,
                "This Monitor isn't registered with the relay".into(),
            )
        })?;
    let m = app
        .relay
        .hub
        .with_store(|s| s.relay_monitor_by_token(&hash(token)))?
        .ok_or_else(|| {
            ApiError(
                StatusCode::UNAUTHORIZED,
                "This Monitor isn't registered with the relay".into(),
            )
        })?;
    Ok(m.id)
}

async fn new_code(State(app): State<App>, headers: HeaderMap) -> ApiResult<Json<Value>> {
    let monitor = monitor_of(&app, &headers)?;
    let mut codes = app.relay.codes.lock().unwrap();
    codes.retain(|_, c| c.expires > Instant::now());
    // One live code per Monitor: a new one ends the old.
    codes.retain(|_, c| c.monitor != monitor);
    let id = loop {
        let id = ng_relay::code::Code::new_id();
        if !codes.contains_key(&id) {
            break id;
        }
    };
    codes.insert(
        id.clone(),
        PairingCode {
            monitor,
            expires: Instant::now() + CODE_LIFETIME,
            opens: 0,
        },
    );
    Ok(Json(json!({ "code_id": id, "expires_in": CODE_LIFETIME.as_secs() })))
}

async fn end_code(State(app): State<App>, headers: HeaderMap, Path(id): Path<String>) -> ApiResult<StatusCode> {
    let monitor = monitor_of(&app, &headers)?;
    let id = id.to_uppercase();
    let mut codes = app.relay.codes.lock().unwrap();
    if codes.get(&id).is_some_and(|c| c.monitor == monitor) {
        codes.remove(&id);
    }
    Ok(StatusCode::NO_CONTENT)
}

async fn monitor_socket(State(app): State<App>, headers: HeaderMap, ws: WebSocketUpgrade) -> Response {
    let monitor = match monitor_of(&app, &headers) {
        Ok(m) => m,
        Err(e) => return e.into_response(),
    };
    let _ = app.relay.hub.with_store(|s| s.touch_relay_monitor(&monitor));
    let relay = app.relay.clone();
    ws.max_message_size(MAX_FRAME)
        .on_upgrade(move |socket| serve_monitor(relay, monitor, socket))
}

async fn serve_monitor(relay: Arc<Relay>, monitor: String, socket: WebSocket) {
    let (tx, mut rx) = mpsc::channel::<Frame>(QUEUE);
    let generation = {
        let mut g = relay.generation.lock().unwrap();
        *g += 1;
        *g
    };
    // A newer connection replaces an older one (and its phones).
    if let Some(old) = relay.links.lock().unwrap().insert(
        monitor.clone(),
        Link {
            tx,
            channels: HashMap::new(),
            next_channel: 1,
            generation,
        },
    ) {
        drop(old);
    }
    tracing::info!(monitor = %monitor, "self-hosted Monitor connected");
    let (mut out, mut inp) = socket.split();
    let mut ping = tokio::time::interval(Duration::from_secs(25));
    loop {
        tokio::select! {
            frame = rx.recv() => match frame {
                Some(f) => if out.send(Message::Binary(f.encode().into())).await.is_err() { break },
                None => break,
            },
            msg = inp.next() => match msg {
                Some(Ok(Message::Binary(b))) => {
                    let Ok(f) = Frame::decode(&b) else { break };
                    if !relay.monitor_frame(&monitor, f) {
                        break;
                    }
                }
                Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                Some(Ok(_)) => {}
            },
            _ = ping.tick() => if out.send(Message::Ping(Vec::new().into())).await.is_err() { break },
        }
    }
    let mut links = relay.links.lock().unwrap();
    if links.get(&monitor).is_some_and(|l| l.generation == generation) {
        links.remove(&monitor);
    }
    tracing::info!(monitor = %monitor, "self-hosted Monitor gone");
}

/// The JSON of a Push frame.
#[derive(Deserialize)]
struct PushRequest {
    /// The APNs device token (hex), or Firebase's token when `android`.
    token: String,
    #[serde(default)]
    android: bool,
    #[serde(default)]
    sandbox: bool,
    #[serde(default)]
    topic: String,
    #[serde(default)]
    background: bool,
    /// The whole APNs payload (`aps` and the sealed `ttng`).
    payload: Value,
}

impl Relay {
    /// A frame from a Monitor; false ends its connection (a broken one).
    fn monitor_frame(&self, monitor: &str, f: Frame) -> bool {
        match f.kind {
            Kind::Data | Kind::Close => {
                let ch = self
                    .links
                    .lock()
                    .unwrap()
                    .get(monitor)
                    .and_then(|l| l.channels.get(&f.channel).cloned());
                if let Some(ch) = ch {
                    if f.kind == Kind::Close {
                        self.close_channel(monitor, f.channel);
                    } else if ch.try_send(f.payload).is_err() {
                        // The phone isn't keeping up (or is gone).
                        self.close_channel(monitor, f.channel);
                    }
                }
                true
            }
            Kind::Push => {
                let notice = |text: &str| {
                    let tx = self.links.lock().unwrap().get(monitor).map(|l| l.tx.clone());
                    if let Some(tx) = tx {
                        let _ = tx.try_send(Frame::new(Kind::Notice, 0, json!({ "refused": text }).to_string()));
                    }
                };
                let Ok(p) = serde_json::from_slice::<PushRequest>(&f.payload) else {
                    notice("That isn't a push request");
                    return true;
                };
                if let Err(why) = check_push(&p) {
                    notice(why);
                    return true;
                }
                if !self.pushes.allow(monitor) {
                    notice("Too many notifications this hour");
                    return true;
                }
                self.token_owner
                    .lock()
                    .unwrap()
                    .insert(p.token.clone(), monitor.to_owned());
                let job = PushJob {
                    apns_token: p.token,
                    topic: p.topic,
                    sandbox: p.sandbox,
                    android: p.android,
                    payload: p.payload,
                    background: p.background,
                };
                tracing::debug!(
                    monitor,
                    sandbox = job.sandbox,
                    android = job.android,
                    "a notification from a home Monitor, passed on"
                );
                if !self.hub.send_push(job) {
                    notice("Notifications are off on this service");
                }
                true
            }
            // Only the relay sends these.
            Kind::Open | Kind::Notice => false,
        }
    }

    fn close_channel(&self, monitor: &str, channel: u32) {
        if let Some(l) = self.links.lock().unwrap().get_mut(monitor) {
            l.channels.remove(&channel);
        }
    }

    /// A phone's connection to a Monitor: its channel number and where its
    /// frames arrive, or why not.
    fn open_channel(&self, monitor: &str, open: Value) -> Result<OpenChannel, (StatusCode, &'static str)> {
        let mut links = self.links.lock().unwrap();
        let link = links.get_mut(monitor).ok_or((
            StatusCode::SERVICE_UNAVAILABLE,
            "That Monitor isn't connected right now",
        ))?;
        if link.channels.len() >= MAX_CHANNELS {
            return Err((StatusCode::TOO_MANY_REQUESTS, "That Monitor has too many connections"));
        }
        let ch = link.next_channel;
        link.next_channel = link.next_channel.wrapping_add(1).max(1);
        let (tx, rx) = mpsc::channel(QUEUE);
        link.channels.insert(ch, tx);
        if link.tx.try_send(Frame::new(Kind::Open, ch, open.to_string())).is_err() {
            link.channels.remove(&ch);
            return Err((
                StatusCode::SERVICE_UNAVAILABLE,
                "That Monitor isn't keeping up right now",
            ));
        }
        Ok((ch, rx, link.tx.clone()))
    }
}

fn check_push(p: &PushRequest) -> Result<(), &'static str> {
    let token_ok = if p.android {
        !p.token.is_empty()
            && p.token.len() <= 4096
            && p.token.chars().all(|c| c.is_ascii_alphanumeric() || "-_:.".contains(c))
    } else {
        !p.token.is_empty() && p.token.len() <= 200 && p.token.chars().all(|c| c.is_ascii_hexdigit())
    };
    if !token_ok {
        return Err("That isn't a device token");
    }
    if !p.payload.is_object() || serde_json::to_vec(&p.payload).map_or(true, |b| b.len() > MAX_PUSH_PAYLOAD) {
        return Err("That notification is too large");
    }
    if p.topic.len() > 155 || !p.topic.chars().all(|c| c.is_ascii_alphanumeric() || ".-".contains(c)) {
        return Err("That isn't an app's ID");
    }
    Ok(())
}

async fn app_socket(
    State(app): State<App>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Path(monitor): Path<String>,
    ws: WebSocketUpgrade,
) -> Response {
    if !app.relay.connects.allow(&client_address(peer, &headers)) {
        return ApiError(
            StatusCode::TOO_MANY_REQUESTS,
            "Too many connections from your network; try again later".into(),
        )
        .into_response();
    }
    connect_phone(app.relay.clone(), monitor, json!({ "kind": "session" }), ws)
}

async fn pair_socket(
    State(app): State<App>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Path(code): Path<String>,
    ws: WebSocketUpgrade,
) -> Response {
    if !app.relay.connects.allow(&client_address(peer, &headers)) {
        return ApiError(
            StatusCode::TOO_MANY_REQUESTS,
            "Too many connections from your network; try again later".into(),
        )
        .into_response();
    }
    let Ok(code) = ng_relay::code::normalize_id(&code) else {
        return ApiError(
            StatusCode::NOT_FOUND,
            "That pairing code has expired. Make a new one on your Monitor.".into(),
        )
        .into_response();
    };
    let monitor = {
        let mut codes = app.relay.codes.lock().unwrap();
        match codes.get_mut(&code) {
            Some(c) if c.expires > Instant::now() && c.opens < CODE_OPENS => {
                c.opens += 1;
                c.monitor.clone()
            }
            _ => {
                codes.remove(&code);
                return ApiError(
                    StatusCode::NOT_FOUND,
                    "That pairing code has expired. Make a new one on your Monitor.".into(),
                )
                .into_response();
            }
        }
    };
    connect_phone(app.relay.clone(), monitor, json!({ "kind": "pair", "code": code }), ws)
}

fn connect_phone(relay: Arc<Relay>, monitor: String, open: Value, ws: WebSocketUpgrade) -> Response {
    let (ch, mut from_monitor, to_monitor) = match relay.open_channel(&monitor, open) {
        Ok(x) => x,
        Err((status, text)) => return ApiError(status, text.into()).into_response(),
    };
    ws.max_message_size(MAX_FRAME - 5).on_upgrade(move |socket| async move {
        let (mut out, mut inp) = socket.split();
        let mut ping = tokio::time::interval(Duration::from_secs(25));
        loop {
            tokio::select! {
                payload = from_monitor.recv() => match payload {
                    Some(p) => if out.send(Message::Binary(p.into())).await.is_err() { break },
                    // The Monitor closed it (or went).
                    None => break,
                },
                msg = inp.next() => match msg {
                    Some(Ok(Message::Binary(b))) => {
                        if to_monitor.try_send(Frame::new(Kind::Data, ch, b.to_vec())).is_err() {
                            break;
                        }
                    }
                    Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                    Some(Ok(_)) => {}
                },
                _ = ping.tick() => if out.send(Message::Ping(Vec::new().into())).await.is_err() { break },
            }
        }
        let _ = to_monitor.try_send(Frame::new(Kind::Close, ch, Vec::new()));
        relay.close_channel(&monitor, ch);
        let _ = out.close().await;
    })
}
