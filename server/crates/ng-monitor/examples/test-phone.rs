//! A pretend phone for trying a real Monitor install: pairs with a code
//! shown by `ng-monitor pair`, opens the encrypted session through the
//! relay, and makes a few calls.
//!
//!   cargo run -p ng-monitor --example test-phone -- RELAY_URL CODE
//!
//! PHONE_KEY (base64, 32 bytes): pair as that phone; PAIR_ONLY=1: only
//! pair, and print `{"monitor_id", "name", "key"}` (the Monitor's key in
//! base64), for a test to give an app the pairing.

use std::time::Duration;

use futures_util::{SinkExt, StreamExt};
use ng_relay::Keys;
use ng_relay::code::Code;
use ng_relay::pairing::AppPairing;
use ng_relay::rpc::Request;
use ng_relay::session::Initiator;
use serde_json::Value;
use tokio_tungstenite::tungstenite::Message;

type Ws = tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn recv(w: &mut Ws) -> anyhow::Result<Vec<u8>> {
    loop {
        match tokio::time::timeout(Duration::from_secs(20), w.next())
            .await?
            .ok_or_else(|| anyhow::anyhow!("closed"))??
        {
            Message::Binary(b) => return Ok(b.to_vec()),
            Message::Close(c) => anyhow::bail!("closed: {c:?}"),
            _ => {}
        }
    }
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let _ = rustls::crypto::ring::default_provider().install_default();
    let args: Vec<String> = std::env::args().collect();
    let (relay, typed) = (
        args.get(1).expect("RELAY_URL"),
        Code::parse(args.get(2).expect("CODE"))?,
    );
    use base64::Engine;
    let b64 = base64::engine::general_purpose::STANDARD;
    let keys = match std::env::var("PHONE_KEY") {
        Ok(k) => Keys::from_private(
            b64.decode(k.trim())?
                .try_into()
                .map_err(|_| anyhow::anyhow!("PHONE_KEY: 32 bytes"))?,
        ),
        Err(_) => Keys::generate(),
    };

    let (mut w, _) = tokio_tungstenite::connect_async(ng_monitor::daemon::relay_ws(
        relay,
        &format!("/v2/relay/pair/{}", typed.id),
    ))
    .await?;
    let (a, m1) = AppPairing::start(&typed, &keys, "Test phone");
    w.send(Message::Binary(m1.into())).await?;
    let m2 = recv(&mut w).await?;
    if m2 == b"expired" || m2 == b"wrong" {
        anyhow::bail!("the Monitor said {}", String::from_utf8_lossy(&m2));
    }
    let (monitor_pub, m3) = a.finish(&m2).map_err(|e| anyhow::anyhow!("pairing: {e}"))?;
    w.send(Message::Binary(m3.into())).await?;
    let answer = String::from_utf8_lossy(&recv(&mut w).await?).into_owned();
    if std::env::var_os("PAIR_ONLY").is_none() {
        println!("pairing: {answer}");
    }
    let me: Value = serde_json::from_slice(&recv(&mut w).await?)?;
    if std::env::var_os("PAIR_ONLY").is_some() {
        println!(
            "{}",
            serde_json::json!({ "monitor_id": me["monitor_id"], "name": me["name"], "key": b64.encode(monitor_pub) })
        );
        return Ok(());
    }
    println!("monitor: {me}");
    let _ = w.close(None).await;
    let monitor_id = me["monitor_id"].as_str().unwrap_or_default().to_owned();
    let (mut w, _) = tokio_tungstenite::connect_async(ng_monitor::daemon::relay_ws(
        relay,
        &format!("/v2/relay/app/{monitor_id}"),
    ))
    .await?;
    let (init, m1) = Initiator::start(&keys, &monitor_pub)?;
    w.send(Message::Binary(m1.into())).await?;
    let mut ch = init.finish(&recv(&mut w).await?)?;
    for (id, path) in [
        (1u64, "/v1/info"),
        (2, "/v1/me"),
        (3, "/v1/servers"),
        (4, "/v1/accounts/me"),
    ] {
        let req = Request {
            id,
            method: Some("GET".into()),
            path: Some(path.into()),
            body: None,
            hello: false,
            subscribe: None,
            unsubscribe: false,
        };
        for p in ch.seal(&serde_json::to_vec(&req)?) {
            w.send(Message::Binary(p.into())).await?;
        }
        loop {
            if let Some(m) = ch.open(&recv(&mut w).await?)? {
                let v: Value = serde_json::from_slice(&m)?;
                if v["id"] == id {
                    println!("GET {path} -> {} {}", v["status"], v["body"]);
                    break;
                }
            }
        }
    }
    Ok(())
}
