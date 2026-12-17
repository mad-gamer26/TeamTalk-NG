//! Setting a Monitor up and pairing phones with it.

use std::time::Duration;

use anyhow::{Context, bail};
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD as B64URL;
use serde_json::{Value, json};

use crate::home::{Home, Settings};

fn http() -> reqwest::Client {
    let _ = rustls::crypto::ring::default_provider().install_default();
    reqwest::Client::builder()
        .timeout(Duration::from_secs(30))
        .build()
        .expect("an HTTP client")
}

async fn error_of(r: reqwest::Response) -> String {
    let status = r.status();
    let v: Value = r.json().await.unwrap_or(Value::Null);
    v["error"]
        .as_str()
        .map(str::to_owned)
        .unwrap_or_else(|| format!("the relay answered {status}"))
}

/// Registers with the relay (once) and makes the Monitor's own sign-up.
pub async fn register(home: &Home, relay: &str, name: &str) -> anyhow::Result<Settings> {
    if let Some(s) = home.settings()? {
        return Ok(s);
    }
    let relay = relay.trim_end_matches('/').to_owned();
    let r = http()
        .post(format!("{relay}/v2/monitors"))
        .json(&json!({ "name": name }))
        .send()
        .await
        .with_context(|| format!("Could not reach {relay}"))?;
    if !r.status().is_success() {
        bail!("The relay refused: {}", error_of(r).await);
    }
    let v: Value = r.json().await?;
    let device_token = B64URL.encode(rand::random::<[u8; 32]>());
    let push_key: [u8; 32] = rand::random();
    let store = home.store()?;
    let device_id = store.add_device(
        name,
        &ng_core::hub::hash(&device_token),
        &push_key,
        &ng_core::push::Prefs::default(),
    )?;
    let s = Settings {
        relay,
        name: v["name"].as_str().unwrap_or(name).to_owned(),
        monitor_id: v["monitor_id"].as_str().context("no monitor_id")?.to_owned(),
        relay_token: v["token"].as_str().context("no token")?.to_owned(),
        device_token,
        device_id,
    };
    home.save_settings(&s)?;
    home.keys()?;
    Ok(s)
}

/// A new pairing code (the relay gives its ID; the secret is made here).
/// Also when it expires (ms).
pub async fn new_code(home: &Home) -> anyhow::Result<(ng_relay::code::Code, i64)> {
    let s = home
        .settings()?
        .context("This Monitor isn't set up yet: run `ng-monitor setup`")?;
    let r = http()
        .post(format!("{}/v2/relay/codes", s.relay))
        .bearer_auth(&s.relay_token)
        .send()
        .await
        .with_context(|| format!("Could not reach {}", s.relay))?;
    if !r.status().is_success() {
        bail!("The relay refused: {}", error_of(r).await);
    }
    let v: Value = r.json().await?;
    let code = ng_relay::code::Code::with_id(v["code_id"].as_str().context("no code_id")?)?;
    let expires = ng_core::store::now_ms() + v["expires_in"].as_i64().unwrap_or(600) * 1000;
    home.store()?.put_pairing_code(&code.id, &code.secret, expires)?;
    Ok((code, expires))
}

/// What the background Monitor last said about itself.
pub fn status(home: &Home) -> Option<Value> {
    let v: Value = serde_json::from_slice(&std::fs::read(home.status_path()).ok()?).ok()?;
    // Fresh: written in the last 30 seconds.
    (ng_core::store::now_ms() - v["updated"].as_i64().unwrap_or(0) < 30_000).then_some(v)
}

/// Shows a code and waits (up to its 10 minutes) for a phone to pair.
pub async fn pair_interactively(home: &Home) -> anyhow::Result<()> {
    let (code, expires) = new_code(home).await?;
    let before = home.store()?.home_phones()?;
    println!();
    println!("To pair your phone, open TeamTalk NG and go to Settings, Monitor, Use my own Monitor. Type this code:");
    println!();
    println!("    {}", code.display());
    println!();
    println!("The code works for 10 minutes, for one phone.");
    if status(home).is_none_or(|s| s["connected"] != true) {
        println!("(The background Monitor isn't connected yet; pairing works once it is.)");
    }
    let end = std::time::Instant::now() + Duration::from_secs(600);
    while std::time::Instant::now() < end {
        tokio::time::sleep(Duration::from_secs(1)).await;
        let now = home.store()?.home_phones()?;
        if let Some(p) = now.iter().find(|p| !before.iter().any(|b| b.key == p.key)) {
            println!("Paired with {}.", p.name);
            return Ok(());
        }
        if home.store()?.live_pairing_code(&code.id)?.is_none() {
            if ng_core::store::now_ms() >= expires {
                break;
            }
            bail!("The code was used up (too many wrong tries). Run `ng-monitor pair` for a new one.");
        }
    }
    bail!("The code expired. Run `ng-monitor pair` for a new one.")
}

/// Waits up to `secs` for the background Monitor to reach the relay.
pub async fn wait_connected(home: &Home, secs: u64) -> bool {
    for _ in 0..secs * 2 {
        if status(home).is_some_and(|s| s["connected"] == true) {
            return true;
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
    }
    false
}

/// A name for this computer.
pub fn computer_name() -> String {
    for var in ["COMPUTERNAME", "HOSTNAME"] {
        if let Ok(n) = std::env::var(var)
            && !n.trim().is_empty()
        {
            return n.trim().to_owned();
        }
    }
    // The Mac's own name ("Matthew's MacBook Air"), else the host name.
    #[cfg(target_os = "macos")]
    if let Some(n) = command_output("scutil", &["--get", "ComputerName"]) {
        return n;
    }
    std::fs::read_to_string("/etc/hostname")
        .ok()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty())
        .or_else(|| command_output("hostname", &[]))
        .unwrap_or_else(|| "My Monitor".into())
}

fn command_output(cmd: &str, args: &[&str]) -> Option<String> {
    let out = std::process::Command::new(cmd).args(args).output().ok()?;
    let s = String::from_utf8_lossy(&out.stdout).trim().to_owned();
    (out.status.success() && !s.is_empty()).then_some(s)
}
