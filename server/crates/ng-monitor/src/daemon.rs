//! The background Monitor: the same engine as the hosted Monitor (TeamTalk
//! sessions, events, conversations, notifications) on its own database,
//! one connection out to the relay, and the phones paired with it reached
//! through that connection, end-to-end encrypted.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use anyhow::Context;
use axum::body::Body;
use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use futures_util::{SinkExt, StreamExt};
use ng_core::hub::{Hub, Options};
use ng_core::push::PushJob;
use ng_relay::code::Code;
use ng_relay::frame::{Frame, Kind};
use ng_relay::pairing::MonitorPairing;
use ng_relay::rpc::{Request, Response, StreamMessage};
use ng_relay::{Keys, session};
use serde_json::{Value, json};
use tokio::sync::{mpsc, watch};
use tokio_tungstenite::tungstenite::Message;
use tower::ServiceExt;

use crate::home::{Home, Settings};

/// How long a phone has for each pairing and handshake step.
const STEP: Duration = Duration::from_secs(30);
/// Frames waiting for the relay.
const OUT_QUEUE: usize = 1024;

/// Everything a channel needs.
#[derive(Clone)]
struct Shared {
    hub: Arc<Hub>,
    keys: Keys,
    settings: Arc<Settings>,
    router: axum::Router,
    push_key: String,
    out: mpsc::Sender<Frame>,
}

/// Runs until `stop` turns true.
pub async fn run(home: Home, mut stop: watch::Receiver<bool>) -> anyhow::Result<()> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let settings = Arc::new(
        home.settings()?
            .context("This Monitor isn't set up yet: run `ng-monitor setup`")?,
    );
    let keys = home.keys()?;
    let store = home.store()?;
    let push_key = store
        .device(settings.device_id)?
        .into_iter()
        .next()
        .map(|d| B64.encode(d.push_key))
        .context("This Monitor's sign-up is missing: run `ng-monitor setup` again")?;
    let limits = ng_core::config::Limits {
        servers_per_device: 100,
        servers_total: 1000,
        registrations_per_address_per_hour: 1,
    };
    let hub = Hub::new(
        store,
        Options {
            client_name: "TeamTalk NG Monitor".into(),
            seal: true,
            allow_private_hosts: true,
            limits,
            connect: true,
        },
    )?;
    let (push_tx, mut push_rx) = mpsc::unbounded_channel::<PushJob>();
    hub.set_push(push_tx);
    let accounts = Arc::new(ng_core::accounts::Accounts::new(
        hub.clone(),
        ng_core::mail::Mailer::new(&ng_core::config::MailConfig::default())?,
    ));
    let packs = Arc::new(ng_core::packs::Packs::new(hub.clone(), home.dir.join("packs"))?);
    let relay = ng_api::relay::Relay::new(hub.clone(), 1);
    let app = ng_api::api::App {
        hub: hub.clone(),
        accounts,
        packs,
        name: settings.name.clone(),
        relay,
    };
    let router = ng_api::api::monitor_router(app);
    hub.reconcile(true);

    // The Monitor's own housekeeping (a home Monitor isn't swept: it's its
    // owner's, used or not).
    {
        let hub = hub.clone();
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(Duration::from_secs(3));
            let mut last_check = std::time::Instant::now();
            loop {
                tick.tick().await;
                hub.expire_pauses();
                hub.reconcile(false);
                if last_check.elapsed() >= Duration::from_secs(3600) {
                    last_check = std::time::Instant::now();
                    hub.check_phones();
                }
            }
        });
    }

    let (out_tx, mut out_rx) = mpsc::channel::<Frame>(OUT_QUEUE);
    // Notifications go to the relay to deliver.
    {
        let out = out_tx.clone();
        tokio::spawn(async move {
            while let Some(job) = push_rx.recv().await {
                let req = json!({
                    "token": job.apns_token, "android": job.android, "sandbox": job.sandbox,
                    "topic": job.topic, "background": job.background, "payload": job.payload,
                });
                let _ = out.try_send(Frame::new(Kind::Push, 0, req.to_string()));
            }
        });
    }
    let shared = Shared {
        hub: hub.clone(),
        keys,
        settings: settings.clone(),
        router,
        push_key,
        out: out_tx.clone(),
    };

    let mut retry = Duration::from_secs(1);
    loop {
        if *stop.borrow() {
            break;
        }
        write_status(&home, &hub, false);
        match connect(&settings).await {
            Ok(ws) => {
                tracing::info!("connected to the relay");
                retry = Duration::from_secs(1);
                write_status(&home, &hub, true);
                let ended = serve(ws, &shared, &mut out_rx, &mut stop, &home).await;
                tracing::info!("the relay connection ended: {ended}");
            }
            Err(e) => tracing::warn!("couldn't reach the relay: {e:#}"),
        }
        write_status(&home, &hub, false);
        tokio::select! {
            _ = tokio::time::sleep(retry) => {}
            _ = stop.changed() => {}
        }
        retry = (retry * 2).min(Duration::from_secs(60));
    }
    hub.stop_all();
    // Not running any more.
    let _ = std::fs::remove_file(home.status_path());
    tokio::time::sleep(Duration::from_millis(300)).await;
    Ok(())
}

type Ws = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

/// The relay's address as a WebSocket URL.
pub fn relay_ws(relay: &str, path: &str) -> String {
    let base = relay.trim_end_matches('/');
    let ws = if let Some(rest) = base.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = base.strip_prefix("http://") {
        format!("ws://{rest}")
    } else {
        base.to_owned()
    };
    format!("{ws}{path}")
}

async fn connect(s: &Settings) -> anyhow::Result<Ws> {
    use tokio_tungstenite::tungstenite::client::IntoClientRequest;
    let mut req = relay_ws(&s.relay, "/v2/relay/monitor").into_client_request()?;
    req.headers_mut()
        .insert("Authorization", format!("Bearer {}", s.relay_token).parse()?);
    let (ws, _) = tokio::time::timeout(Duration::from_secs(20), tokio_tungstenite::connect_async(req))
        .await
        .context("timed out")??;
    Ok(ws)
}

/// One relay connection: frames in and out until it ends.
async fn serve(
    ws: Ws,
    shared: &Shared,
    out_rx: &mut mpsc::Receiver<Frame>,
    stop: &mut watch::Receiver<bool>,
    home: &Home,
) -> String {
    let (mut sink, mut stream) = ws.split();
    let mut channels: HashMap<u32, mpsc::Sender<Vec<u8>>> = HashMap::new();
    let mut status = tokio::time::interval(Duration::from_secs(10));
    loop {
        tokio::select! {
            frame = out_rx.recv() => {
                let Some(f) = frame else { return "stopped".into() };
                if f.kind == Kind::Close {
                    channels.remove(&f.channel);
                }
                if let Err(e) = sink.send(Message::Binary(f.encode().into())).await {
                    return format!("sending failed: {e}");
                }
            }
            msg = stream.next() => match msg {
                Some(Ok(Message::Binary(b))) => {
                    let Ok(f) = Frame::decode(&b) else { return "the relay sent a broken frame".into() };
                    match f.kind {
                        Kind::Open => {
                            let (tx, rx) = mpsc::channel(256);
                            channels.insert(f.channel, tx);
                            let open: Value = serde_json::from_slice(&f.payload).unwrap_or(Value::Null);
                            tokio::spawn(phone(shared.clone(), f.channel, open, rx));
                        }
                        Kind::Data => {
                            if let Some(tx) = channels.get(&f.channel)
                                && tx.try_send(f.payload).is_err()
                            {
                                channels.remove(&f.channel);
                                let _ = shared.out.try_send(Frame::new(Kind::Close, f.channel, Vec::new()));
                            }
                        }
                        Kind::Close => {
                            channels.remove(&f.channel);
                        }
                        Kind::Notice => {
                            let n: Value = serde_json::from_slice(&f.payload).unwrap_or(Value::Null);
                            if let Some(token) = n["gone"].as_str() {
                                shared.hub.forget_apns_token(token);
                            }
                            if let Some(why) = n["refused"].as_str() {
                                tracing::warn!("the relay refused a notification: {why}");
                            }
                        }
                        Kind::Push => {}
                    }
                }
                Some(Ok(Message::Close(_))) | None => return "closed".into(),
                Some(Err(e)) => return format!("{e}"),
                Some(Ok(_)) => {}
            },
            _ = status.tick() => write_status(home, &shared.hub, true),
            _ = stop.changed() => {
                let _ = sink.send(Message::Close(None)).await;
                return "stopping".into();
            }
        }
    }
}

async fn next(rx: &mut mpsc::Receiver<Vec<u8>>) -> Option<Vec<u8>> {
    tokio::time::timeout(STEP, rx.recv()).await.ok().flatten()
}

/// One phone's connection.
async fn phone(shared: Shared, ch: u32, open: Value, mut rx: mpsc::Receiver<Vec<u8>>) {
    let send = |payload: Vec<u8>| {
        let _ = shared.out.try_send(Frame::new(Kind::Data, ch, payload));
    };
    match open["kind"].as_str() {
        Some("pair") => pair(&shared, ch, open["code"].as_str().unwrap_or(""), &mut rx, &send).await,
        Some("session") => session_loop(&shared, ch, &mut rx).await,
        _ => {}
    }
    let _ = shared.out.try_send(Frame::new(Kind::Close, ch, Vec::new()));
}

async fn pair(shared: &Shared, _ch: u32, code_id: &str, rx: &mut mpsc::Receiver<Vec<u8>>, send: &impl Fn(Vec<u8>)) {
    let Some(msg1) = next(rx).await else { return };
    let code = shared.hub.with_store(|s| s.live_pairing_code(code_id)).ok().flatten();
    let Some(code) = code else {
        send(b"expired".to_vec());
        return;
    };
    let full = Code {
        id: code.id.clone(),
        secret: code.secret.clone(),
    };
    let Ok((p, msg2)) = MonitorPairing::respond(&full, &shared.keys, &msg1) else {
        send(b"wrong".to_vec());
        return;
    };
    send(msg2);
    let Some(msg3) = next(rx).await else { return };
    match p.finish(&msg3) {
        Ok((key, name)) => {
            let key = B64.encode(key);
            let saved = shared.hub.with_store(|s| {
                s.add_phone(&key, if name.is_empty() { "Phone" } else { &name })?;
                s.pairing_code_used(&code.id)
            });
            if saved.is_ok() {
                tracing::info!(phone = %name, "a phone paired");
                send(b"paired".to_vec());
                // Which Monitor this is, to reach it from now on. (Not secret,
                // and the session's handshake proves the Monitor's key.)
                let me = serde_json::json!({ "monitor_id": shared.settings.monitor_id, "name": shared.settings.name });
                send(serde_json::to_vec(&me).unwrap_or_default());
            }
        }
        Err(_) => {
            let _ = shared.hub.with_store(|s| s.pairing_code_failed(&code.id));
            send(b"wrong".to_vec());
        }
    }
}

async fn session_loop(shared: &Shared, ch: u32, rx: &mut mpsc::Receiver<Vec<u8>>) {
    let Some(msg1) = next(rx).await else { return };
    let hub = shared.hub.clone();
    let Ok((msg2, mut channel, phone_key)) = session::respond(&shared.keys, &msg1, |k| {
        hub.with_store(|s| s.is_paired(&B64.encode(k))).unwrap_or(false)
    }) else {
        return;
    };
    let _ = shared.out.try_send(Frame::new(Kind::Data, ch, msg2));
    let phone = B64.encode(phone_key);
    let _ = shared.hub.with_store(|s| s.touch_phone(&phone));
    // Messages to the phone (replies, and its event streams) are sealed here.
    let (reply_tx, mut reply_rx) = mpsc::channel::<Value>(256);
    let mut streams: HashMap<u64, tokio::task::JoinHandle<()>> = HashMap::new();
    loop {
        tokio::select! {
            piece = rx.recv() => {
                let Some(piece) = piece else { break };
                match channel.open(&piece) {
                    Ok(Some(message)) => {
                        // A phone unpaired meanwhile loses its connection.
                        if !shared.hub.with_store(|s| s.is_paired(&phone)).unwrap_or(false) {
                            break;
                        }
                        let Ok(req) = serde_json::from_slice::<Request>(&message) else { break };
                        if req.unsubscribe {
                            if let Some(t) = streams.remove(&req.id) {
                                t.abort();
                            }
                            continue;
                        }
                        if let Some(sub) = req.subscribe.clone() {
                            if streams.len() >= 8 {
                                let _ = reply_tx.try_send(json!(Response { id: req.id, status: 429, body: json!({ "error": "Too many event streams" }) }));
                                continue;
                            }
                            streams.insert(req.id, tokio::spawn(follow(shared.hub.clone(), shared.settings.device_id, req.id, sub.since, reply_tx.clone())));
                            continue;
                        }
                        let shared = shared.clone();
                        let reply_tx = reply_tx.clone();
                        tokio::spawn(async move {
                            let r = answer(&shared, req).await;
                            let _ = reply_tx.send(json!(r)).await;
                        });
                    }
                    Ok(None) => {}
                    // Damaged or replayed: this connection is over.
                    Err(_) => break,
                }
            }
            reply = reply_rx.recv() => {
                let Some(v) = reply else { break };
                for p in channel.seal(v.to_string().as_bytes()) {
                    if shared.out.send(Frame::new(Kind::Data, ch, p)).await.is_err() {
                        break;
                    }
                }
            }
        }
    }
    for (_, t) in streams {
        t.abort();
    }
}

/// One request: `hello`, or an API call through the same routes as the
/// hosted Monitor's.
async fn answer(shared: &Shared, req: Request) -> Response {
    if req.hello {
        return Response {
            id: req.id,
            status: 200,
            body: json!({ "name": shared.settings.name, "push_key": shared.push_key, "device_id": shared.settings.device_id, "version": env!("CARGO_PKG_VERSION") }),
        };
    }
    let (Some(method), Some(path)) = (req.method.clone(), req.path.clone()) else {
        return Response {
            id: req.id,
            status: 400,
            body: json!({ "error": "A request needs a method and a path" }),
        };
    };
    if !ng_relay::rpc::allowed(&method, &path) {
        return Response {
            id: req.id,
            status: 404,
            body: json!({ "error": "That isn't part of a self-hosted Monitor" }),
        };
    }
    let body = match &req.body {
        Some(v) => Body::from(v.to_string()),
        None => Body::empty(),
    };
    let Ok(mut http) = axum::http::Request::builder()
        .method(method.as_str())
        .uri(path)
        .header("authorization", format!("Bearer {}", shared.settings.device_token))
        .header("content-type", "application/json")
        .body(body)
    else {
        return Response {
            id: req.id,
            status: 400,
            body: json!({ "error": "That request is malformed" }),
        };
    };
    http.extensions_mut()
        .insert(axum::extract::ConnectInfo(SocketAddr::from(([127, 0, 0, 1], 0))));
    let Ok(res) = shared.router.clone().oneshot(http).await;
    let status = res.status().as_u16();
    let bytes = http_body_util::BodyExt::collect(res.into_body())
        .await
        .map(|b| b.to_bytes())
        .unwrap_or_default();
    let body = if bytes.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&bytes).unwrap_or(Value::Null)
    };
    Response {
        id: req.id,
        status,
        body,
    }
}

/// The hosted Monitor's WebSocket messages, as a stream inside the channel.
async fn follow(hub: Arc<Hub>, owner: i64, stream: u64, since: Option<i64>, out: mpsc::Sender<Value>) {
    let send = |message: Value| {
        let out = out.clone();
        async move { out.send(json!(StreamMessage { stream, message })).await.is_ok() }
    };
    let mut live = hub.subscribe();
    let mut last = hub.last_seq();
    if since.is_some_and(|s| s > last) && !send(json!({ "type": "reset", "seq": last })).await {
        return;
    }
    if let Some(since) = since.filter(|s| *s < last) {
        let first = hub.with_store(|s| s.first_seq()).unwrap_or(0);
        if since > 0 && since + 1 < first || last - since > 2000 {
            if !send(json!({ "type": "reset", "seq": last })).await {
                return;
            }
        } else {
            let mut from = since;
            loop {
                let Ok(batch) = hub.with_store(|s| s.events_since(from, owner, None, 500)) else {
                    return;
                };
                if batch.is_empty() {
                    break;
                }
                for e in batch {
                    from = e.seq;
                    if !send(json!({ "type": "event", "event": e })).await {
                        return;
                    }
                }
            }
            last = from.max(last);
        }
    }
    if !send(json!({ "type": "ready", "seq": last })).await {
        return;
    }
    loop {
        match live.recv().await {
            Ok(e) if e.seq <= last => {}
            Ok(e) if hub.owner_of(e.server_id) != Some(owner) => {}
            Ok(e) => {
                last = e.seq;
                if !send(json!({ "type": "event", "event": e })).await {
                    return;
                }
            }
            Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                if !send(json!({ "type": "reset", "seq": hub.last_seq() })).await {
                    return;
                }
            }
            Err(_) => return,
        }
    }
}

fn write_status(home: &Home, hub: &Hub, connected: bool) {
    let (phones, servers) = hub
        .with_store(|s| Ok((s.home_phones()?.len(), s.count_servers(None)?)))
        .unwrap_or((0, 0));
    let v = json!({ "connected": connected, "phones": phones, "servers": servers, "updated": ng_core::store::now_ms(), "pid": std::process::id() });
    let _ = crate::home::write_private(&home.status_path(), v.to_string().as_bytes());
}
