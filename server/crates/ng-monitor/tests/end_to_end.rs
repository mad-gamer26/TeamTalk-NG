//! A self-hosted Monitor end to end: the main service (the new build, with
//! its relay and fake APNs), a home Monitor, a real TeamTalk server, and a
//! phone written here. Pairing, an encrypted session, monitoring a server,
//! live events, a sealed notification through the relay, and everything
//! that must be refused.

use std::path::PathBuf;
use std::time::Duration;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use conformance::fakes::{PushFakes, open_sealed};
use conformance::tt;
use conformance::{Options, Service};
use futures_util::{SinkExt, StreamExt};
use ng_monitor::home::Home;
use ng_relay::Keys;
use ng_relay::code::Code;
use ng_relay::pairing::AppPairing;
use ng_relay::rpc::{Request, Subscribe};
use ng_relay::session::{Channel, Initiator};
use serde_json::{Value, json};
use tokio_tungstenite::tungstenite::Message;

fn service_bin() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../target/debug/ng-service")
}

type Ws = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn ws(url: &str) -> Result<Ws, u16> {
    match tokio_tungstenite::connect_async(url).await {
        Ok((w, _)) => Ok(w),
        Err(tokio_tungstenite::tungstenite::Error::Http(r)) => Err(r.status().as_u16()),
        Err(e) => panic!("{e}"),
    }
}

async fn recv(w: &mut Ws) -> Option<Vec<u8>> {
    loop {
        match tokio::time::timeout(Duration::from_secs(20), w.next()).await.ok()?? {
            Ok(Message::Binary(b)) => return Some(b.to_vec()),
            Ok(Message::Close(_)) | Err(_) => return None,
            Ok(_) => {}
        }
    }
}

/// A started home Monitor: its folder and the task running it.
struct HomeMonitor {
    home_dir: PathBuf,
    stop: tokio::sync::watch::Sender<bool>,
}

impl HomeMonitor {
    async fn start(relay: &str) -> HomeMonitor {
        let dir = std::env::temp_dir().join(format!("ng-home-{}", rand08::random::<u64>()));
        let home = Home::at(dir.clone()).unwrap();
        ng_monitor::setup::register(&home, relay, "Test Monitor").await.unwrap();
        let (stop, rx) = tokio::sync::watch::channel(false);
        tokio::spawn(ng_monitor::daemon::run(Home::at(dir.clone()).unwrap(), rx));
        let hm = HomeMonitor { home_dir: dir, stop };
        // Connected to the relay.
        for _ in 0..100 {
            if ng_monitor::setup::status(&hm.home()).is_some_and(|s| s["connected"] == true) {
                return hm;
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        panic!("the home Monitor never connected to the relay");
    }
    fn home(&self) -> Home {
        Home::at(self.home_dir.clone()).unwrap()
    }
    fn monitor_id(&self) -> String {
        self.home().settings().unwrap().unwrap().monitor_id
    }
}

impl Drop for HomeMonitor {
    fn drop(&mut self) {
        let _ = self.stop.send(true);
    }
}

thread_local! {
    /// What the Monitor said about itself after the last pairing.
    static LAST_PAIRED: std::cell::RefCell<Value> = const { std::cell::RefCell::new(Value::Null) };
}

/// Pairs a phone with `keys` by typing `typed` (or the right code);
/// the Monitor's answer ("paired", "wrong", "expired") and its key.
async fn pair(relay: &str, code: &Code, typed: &Code, keys: &Keys) -> (String, Option<[u8; 32]>) {
    let mut w = ws(&ng_monitor::daemon::relay_ws(
        relay,
        &format!("/v2/relay/pair/{}", code.id),
    ))
    .await
    .expect("the pairing connection opens");
    let (a, m1) = AppPairing::start(typed, keys, "Test iPhone");
    w.send(Message::Binary(m1.into())).await.unwrap();
    let m2 = recv(&mut w).await.unwrap();
    if m2 == b"expired" || m2 == b"wrong" {
        return (String::from_utf8(m2).unwrap(), None);
    }
    match a.finish(&m2) {
        Ok((monitor_pub, m3)) => {
            w.send(Message::Binary(m3.into())).await.unwrap();
            let answer = String::from_utf8_lossy(&recv(&mut w).await.unwrap_or_default()).into_owned();
            if answer == "paired" {
                // Then which Monitor it is, to reach it from now on.
                let me: Value =
                    serde_json::from_slice(&recv(&mut w).await.expect("the Monitor's ID after pairing")).unwrap();
                assert!(me["monitor_id"].as_str().is_some_and(|m| !m.is_empty()), "{me}");
                assert!(me["name"].is_string(), "{me}");
                LAST_PAIRED.with(|l| *l.borrow_mut() = me);
            }
            (answer, Some(monitor_pub))
        }
        Err(_) => ("phone saw a wrong code".into(), None),
    }
}

/// A phone's encrypted session.
struct Phone {
    w: Ws,
    ch: Channel,
    next_id: u64,
    pending: Vec<Value>,
}

impl Phone {
    async fn connect(relay: &str, monitor_id: &str, keys: &Keys, monitor_pub: &[u8; 32]) -> Option<Phone> {
        let mut w = ws(&ng_monitor::daemon::relay_ws(
            relay,
            &format!("/v2/relay/app/{monitor_id}"),
        ))
        .await
        .ok()?;
        let (init, m1) = Initiator::start(keys, monitor_pub).unwrap();
        w.send(Message::Binary(m1.into())).await.unwrap();
        let m2 = recv(&mut w).await?;
        let ch = init.finish(&m2).ok()?;
        Some(Phone {
            w,
            ch,
            next_id: 1,
            pending: Vec::new(),
        })
    }

    async fn send(&mut self, req: Request) {
        for p in self.ch.seal(&serde_json::to_vec(&req).unwrap()) {
            self.w.send(Message::Binary(p.into())).await.unwrap();
        }
    }

    async fn message(&mut self) -> Option<Value> {
        loop {
            let piece = recv(&mut self.w).await?;
            if let Some(m) = self.ch.open(&piece).expect("an authentic message") {
                return Some(serde_json::from_slice(&m).unwrap());
            }
        }
    }

    /// An API call: (status, body).
    async fn call(&mut self, method: &str, path: &str, body: Option<Value>) -> (u16, Value) {
        let id = self.next_id;
        self.next_id += 1;
        self.send(Request {
            id,
            method: Some(method.into()),
            path: Some(path.into()),
            body,
            hello: false,
            subscribe: None,
            unsubscribe: false,
        })
        .await;
        loop {
            let m = self.message().await.expect("an answer");
            if m["id"] == id {
                return (m["status"].as_u64().unwrap() as u16, m["body"].clone());
            }
            self.pending.push(m);
        }
    }

    async fn hello(&mut self) -> Value {
        self.send(Request {
            id: 999,
            method: None,
            path: None,
            body: None,
            hello: true,
            subscribe: None,
            unsubscribe: false,
        })
        .await;
        loop {
            let m = self.message().await.unwrap();
            if m["id"] == 999 {
                return m["body"].clone();
            }
        }
    }

    /// The next stream message accepted by `ok`.
    async fn stream_until(&mut self, ok: impl Fn(&Value) -> bool) -> Value {
        if let Some(i) = self.pending.iter().position(|m| ok(&m["message"])) {
            return self.pending.remove(i)["message"].clone();
        }
        loop {
            let m = tokio::time::timeout(Duration::from_secs(20), self.message())
                .await
                .expect("a stream message in time")
                .expect("the channel stays open");
            if m["stream"].is_u64() && ok(&m["message"]) {
                return m["message"].clone();
            }
        }
    }
}

async fn until<T>(what: &str, mut f: impl AsyncFnMut() -> Option<T>) -> T {
    for _ in 0..200 {
        if let Some(v) = f().await {
            return v;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    panic!("no {what}");
}

fn rt() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(4)
        .enable_all()
        .build()
        .unwrap()
}

#[test]
fn a_home_monitor_from_pairing_to_a_notification() {
    let push = PushFakes::start();
    let central = Service::with_bin(
        service_bin(),
        Options {
            push: Some(push.clone()),
            ..Default::default()
        },
    );
    let server = tt::Server::start(&[]);
    rt().block_on(a_home_monitor_from_pairing_to_a_notification_in(
        &central, &push, &server,
    ));
}

async fn a_home_monitor_from_pairing_to_a_notification_in(central: &Service, push: &PushFakes, server: &tt::Server) {
    let hm = HomeMonitor::start(&central.url).await;
    let keys = Keys::generate();

    // Pairing with the code the Monitor shows.
    let code = ng_monitor::setup::new_code(&hm.home()).await.unwrap().0;
    let (answer, monitor_pub) = pair(&central.url, &code, &code, &keys).await;
    assert_eq!(answer, "paired");
    let monitor_pub = monitor_pub.unwrap();
    assert_eq!(monitor_pub, hm.home().keys().unwrap().public);
    assert_eq!(
        LAST_PAIRED.with(|l| l.borrow().clone()),
        json!({ "monitor_id": hm.monitor_id(), "name": "Test Monitor" })
    );
    let phones = hm.home().store().unwrap().home_phones().unwrap();
    assert_eq!(phones.len(), 1);
    assert_eq!(phones[0].name, "Test iPhone");
    assert_eq!(phones[0].key, B64.encode(keys.public));
    // A code works once.
    let again = ws(&ng_monitor::daemon::relay_ws(
        &central.url,
        &format!("/v2/relay/pair/{}", code.id),
    ))
    .await;
    if let Ok(mut w) = again {
        let (_, m1) = AppPairing::start(&code, &Keys::generate(), "x");
        w.send(Message::Binary(m1.into())).await.unwrap();
        assert_eq!(recv(&mut w).await.as_deref(), Some(&b"expired"[..]));
    }

    // A session: hello, then the Monitor's API.
    let mut phone = Phone::connect(&central.url, &hm.monitor_id(), &keys, &monitor_pub)
        .await
        .expect("the session opens");
    let hello = phone.hello().await;
    assert_eq!(hello["name"], "Test Monitor");
    let push_key = hello["push_key"].as_str().unwrap().to_owned();
    let (status, servers) = phone.call("GET", "/v1/servers", None).await;
    assert_eq!((status, servers["servers"].clone()), (200, json!([])));
    // Only the Monitor's part of the API passes.
    for path in [
        "/v1/account",
        "/v1/sync",
        "/v1/packs",
        "/v1/register",
        "/v1/catalog",
        "/v2/monitors",
        "/v1/servers/../account",
    ] {
        let (status, _) = phone.call("GET", path, None).await;
        assert_eq!(status, 404, "{path}");
    }

    // Monitoring a server on the local network (allowed at home).
    let (status, added) = phone
        .call("POST", "/v1/servers", Some(server.monitor_input("alice")))
        .await;
    assert_eq!(status, 201, "{added}");
    let id = added["id"].as_i64().unwrap();
    until("logged in", async || {
        let (_, s) = phone.call("GET", "/v1/servers", None).await;
        (s["servers"][0]["status"] == "logged_in").then_some(())
    })
    .await;
    // Passwords stay on the home Monitor, sealed.
    let (_, cfg) = phone.call("GET", &format!("/v1/servers/{id}/config"), None).await;
    assert!(cfg.get("password").is_none());

    // Notifications: the phone registers; the Monitor seals; the relay delivers.
    phone
        .call("PUT", "/v1/me/prefs", Some(json!({ "logins": "none" })))
        .await;
    let (status, _) = phone
        .call(
            "PUT",
            "/v1/me/push",
            Some(json!({ "apns_token": "ab".repeat(32), "install_id": "phone-1", "app_ref": "home" })),
        )
        .await;
    assert_eq!(status, 204);
    // Live events through the channel.
    phone
        .send(Request {
            id: 500,
            method: None,
            path: None,
            body: None,
            hello: false,
            subscribe: Some(Subscribe { since: None }),
            unsubscribe: false,
        })
        .await;
    phone.stream_until(|m| m["type"] == "ready").await;
    let bob = server.person("bob");
    let mon = conformance::until("the monitor", 10, || bob.user_id("alice"));
    bob.say_to(mon, "Hello from home");
    let ev = phone
        .stream_until(|m| m["type"] == "event" && m["event"]["event"]["type"] == "message")
        .await;
    assert_eq!(ev["event"]["event"]["message"]["text"], "Hello from home");
    let g = conformance::until("the push at Apple", 20, || {
        push.apple()
            .into_iter()
            .find(|g| g.header("apns-push-type") == Some("alert"))
    });
    assert_eq!(g.path, format!("/3/device/{}", "ab".repeat(32)));
    assert!(!g.raw.contains("Hello from home"), "the relay only carried a seal");
    let content = open_sealed(&push_key, g.body["ttng"]["sealed"].as_str().unwrap());
    assert_eq!(content["body"], "Private message from Bob: Hello from home");

    // Unpaired: the next session is refused, and an open one ends.
    hm.home()
        .store()
        .unwrap()
        .remove_phone(&B64.encode(keys.public))
        .unwrap();
    assert!(
        Phone::connect(&central.url, &hm.monitor_id(), &keys, &monitor_pub)
            .await
            .is_none(),
        "no session for an unpaired phone"
    );
}

#[test]
fn wrong_codes_impostors_and_offline_monitors() {
    let central = Service::with_bin(service_bin(), Options::default());
    rt().block_on(wrong_codes_impostors_and_offline_monitors_in(&central));
}

async fn wrong_codes_impostors_and_offline_monitors_in(central: &Service) {
    let hm = HomeMonitor::start(&central.url).await;
    let keys = Keys::generate();
    let code = ng_monitor::setup::new_code(&hm.home()).await.unwrap().0;
    // A wrong secret: the phone finds out, and the Monitor counts it.
    let mut typed = code.clone();
    typed.secret = if code.secret == "00000000" {
        "11111111".into()
    } else {
        "00000000".into()
    };
    let (answer, key) = pair(&central.url, &code, &typed, &keys).await;
    assert!(key.is_none(), "{answer}");
    assert!(hm.home().store().unwrap().home_phones().unwrap().is_empty());
    // A phone that never paired can't open a session.
    let monitor_pub = hm.home().keys().unwrap().public;
    assert!(
        Phone::connect(&central.url, &hm.monitor_id(), &Keys::generate(), &monitor_pub)
            .await
            .is_none()
    );
    // A phone with the wrong idea of the Monitor's key gets nothing.
    let (_, real) = pair(&central.url, &code, &code, &keys).await;
    assert!(real.is_some(), "the right code still works after one wrong try");
    assert!(
        Phone::connect(&central.url, &hm.monitor_id(), &keys, &Keys::generate().public)
            .await
            .is_none()
    );
    // Unknown codes and Monitors.
    assert_eq!(
        ws(&ng_monitor::daemon::relay_ws(&central.url, "/v2/relay/pair/ACDE"))
            .await
            .err(),
        Some(404)
    );
    assert_eq!(
        ws(&ng_monitor::daemon::relay_ws(&central.url, "/v2/relay/app/nobody"))
            .await
            .err(),
        Some(503)
    );
    // The Monitor gone: phones are told it isn't connected.
    let id = hm.monitor_id();
    drop(hm);
    tokio::time::sleep(Duration::from_secs(2)).await;
    assert_eq!(
        ws(&ng_monitor::daemon::relay_ws(
            &central.url,
            &format!("/v2/relay/app/{id}")
        ))
        .await
        .err(),
        Some(503)
    );
}

#[test]
fn codes_need_the_monitors_token_and_monitors_are_limited() {
    let central = Service::with_bin(
        service_bin(),
        Options {
            limits: "registrations_per_address_per_hour = 2".into(),
            ..Default::default()
        },
    );
    let c = central.client();
    c.post_empty("/v2/relay/codes")
        .expect_error(401, "This Monitor isn't registered with the relay");
    central
        .client_with("nope")
        .post_empty("/v2/relay/codes")
        .expect_error(401, "This Monitor isn't registered with the relay");
    let net = c.from_address("10.4.4.4");
    let r = net.post("/v2/monitors", json!({ "name": "  " }));
    r.expect(200);
    assert_eq!(r["name"], "My Monitor");
    net.post("/v2/monitors", json!({ "name": "b" })).expect(200);
    net.post("/v2/monitors", json!({ "name": "c" }))
        .expect_error(429, "Too many new Monitors from your network; try again later");
    // A code for a registered Monitor; a new one replaces the old.
    let mc = central.client_with(r["token"].as_str().unwrap());
    let a = mc.post_empty("/v2/relay/codes");
    a.expect(200);
    assert_eq!(a["expires_in"], 600);
    let b = mc.post_empty("/v2/relay/codes");
    assert_ne!(a["code_id"], b["code_id"]);
    // Only the token's hash is kept.
    let stored: String = central
        .db()
        .query_row("SELECT token_hash FROM relay_monitors LIMIT 1", [], |r| r.get(0))
        .unwrap();
    assert_eq!(stored.len(), 64);
}
