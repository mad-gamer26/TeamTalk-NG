//! The conformance suite's harness: a build of the service (`NG_BIN`, the
//! old ngmon by default) started on a free port with its own config, data
//! and mail outbox; fake Apple and Google push endpoints that record what
//! they get; a real TeamTalk server (tt5srv) with people to act; and a way
//! to move the service's clock by editing its database.
//!
//! Every test makes its own service, so tests run in parallel and leave
//! nothing behind.

pub mod fakes;
pub mod http;
pub mod tt;

use std::net::TcpListener;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

pub use http::{Client, Reply};
pub use serde_json::{Value, json};

/// The build under test.
pub fn bin() -> PathBuf {
    std::env::var_os("NG_BIN")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(std::env::var("HOME").unwrap()).join("ngmon/src-build/target/release/ngmon"))
}

/// Whether the build under test is the old ngmon (the default) rather
/// than the new service (`NG_EXPECT=new`).
pub fn testing_old() -> bool {
    std::env::var("NG_EXPECT").map_or(true, |v| v != "new")
}

/// A behaviour the old ngmon gets wrong (docs/old-bugs.md): true when
/// testing it, so the test skips that check (and says so).
/// NG Account's server sync (and Monitors moved between accounts and
/// sign-ups): only in the old service. The new one ended it (410 Gone), so
/// its tests run against the old binary only, as the record of what it did.
pub fn sync_gone() -> bool {
    !testing_old()
}

pub fn old_bug(what: &str) -> bool {
    if testing_old() {
        eprintln!("old ngmon bug (docs/old-bugs.md), check skipped: {what}");
        true
    } else {
        false
    }
}

pub fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port()
}

/// Options for a service under test.
#[derive(Clone)]
pub struct Options {
    /// Extra TOML for the top level (before any table).
    pub top: String,
    /// `[limits]` lines.
    pub limits: String,
    /// Mail: an outbox (true) or none (false).
    pub mail: bool,
    /// Push to the fakes (APNs and FCM).
    pub push: Option<fakes::PushFakes>,
    pub encrypt: bool,
}

impl Default for Options {
    fn default() -> Self {
        Options {
            top: String::new(),
            limits: String::new(),
            mail: true,
            push: None,
            encrypt: true,
        }
    }
}

/// A running service with its own folder.
pub struct Service {
    pub dir: PathBuf,
    /// Its own name (client_name), so a test knows it reached this one.
    pub name: String,
    pub port: u16,
    pub url: String,
    child: Option<Child>,
    pub options: Options,
    /// The build it runs.
    pub bin: PathBuf,
}

impl Service {
    pub fn start() -> Service {
        Service::with(Options::default())
    }

    pub fn with(options: Options) -> Service {
        Service::with_bin(bin(), options)
    }

    /// A given build (the self-hosted Monitor's tests start the new service).
    pub fn with_bin(bin: PathBuf, options: Options) -> Service {
        let dir = std::env::temp_dir().join(format!("ng-conf-{}-{}", std::process::id(), rand::random::<u64>()));
        std::fs::create_dir_all(dir.join("outbox")).unwrap();
        let port = free_port();
        let name = format!("Conformance {}", rand::random::<u64>());
        let mut s = Service {
            dir,
            name,
            port,
            url: format!("http://127.0.0.1:{port}"),
            child: None,
            options,
            bin,
        };
        s.write_config();
        s.run();
        s
    }

    fn write_config(&self) {
        let o = &self.options;
        let mut cfg = format!(
            "listen = \"127.0.0.1:{}\"\nclient_name = \"{}\"\ndata_dir = \"data\"\npacks_dir = \"packs\"\nsecret_key_file = \"secret.key\"\nallow_private_hosts = true\n{}\n",
            self.port, self.name, o.top
        );
        cfg += &format!("[limits]\n{}\n", o.limits);
        match &o.push {
            None => cfg += "[push]\nmode = \"none\"\n",
            Some(p) => {
                cfg += &format!("[push]\nmode = \"apns\"\nencrypt = {}\n", o.encrypt);
                cfg += &format!(
                    "[push.apns]\nkey_file = \"{}\"\nkey_id = \"KEYID12345\"\nteam_id = \"TEAMID1234\"\ntopic = \"com.example.app\"\nextra_topics = [\"com.example.app.dev\"]\nendpoint = \"{}\"\n",
                    p.apns_key.display(),
                    p.apns_url()
                );
                cfg += &format!(
                    "[push.fcm]\nservice_account_file = \"{}\"\nendpoint = \"{}\"\n",
                    p.fcm_account.display(),
                    p.fcm_url()
                );
            }
        }
        if o.mail {
            cfg += "[mail]\nmode = \"outbox\"\noutbox = \"outbox\"\nfrom = \"Test <test@example.com>\"\n";
        } else {
            cfg += "[mail]\nmode = \"none\"\n";
        }
        std::fs::write(self.dir.join("ngmon.toml"), cfg).unwrap();
    }

    /// Starts it; another test's service took the port meanwhile: a new one.
    fn run(&mut self) {
        for _ in 0..10 {
            if self.try_run() {
                return;
            }
            self.port = free_port();
            self.url = format!("http://127.0.0.1:{}", self.port);
            self.write_config();
        }
        panic!("the service never started; its log:\n{}", self.log());
    }

    fn try_run(&mut self) -> bool {
        let log = std::fs::File::create(self.dir.join("service.log")).unwrap();
        let child = Command::new(&self.bin)
            .arg("--config")
            .arg(self.dir.join("ngmon.toml"))
            .arg("serve")
            .current_dir(&self.dir)
            .env("NGMON_LOG", "ngmon=debug")
            .stdout(Stdio::null())
            .stderr(log)
            .spawn()
            .unwrap_or_else(|e| panic!("the service {} didn't start: {e}", bin().display()));
        self.child = Some(child);
        let end = Instant::now() + Duration::from_secs(20);
        loop {
            let info: Option<Value> = reqwest::blocking::get(format!("{}/v1/info", self.url))
                .ok()
                .and_then(|r| r.json().ok());
            if info.is_some_and(|i| i["name"] == self.name.as_str()) {
                return true;
            }
            if self
                .child
                .as_mut()
                .is_some_and(|c| c.try_wait().ok().flatten().is_some())
            {
                // It stopped (the port was taken): try another.
                self.child = None;
                return false;
            }
            assert!(
                Instant::now() < end,
                "the service didn't answer; its log:\n{}",
                self.log()
            );
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    /// What the service logged so far.
    pub fn log(&self) -> String {
        std::fs::read_to_string(self.dir.join("service.log")).unwrap_or_default()
    }

    pub fn stop(&mut self) {
        if let Some(mut c) = self.child.take() {
            let _ = c.kill();
            let _ = c.wait();
        }
    }

    /// Stops and starts it again with the same data (what a restart does:
    /// sweeps, the in-memory limits forgotten, sessions started again).
    pub fn restart(&mut self) {
        self.stop();
        self.run();
    }

    pub fn client(&self) -> Client {
        Client::new(&self.url, None)
    }

    pub fn client_with(&self, token: &str) -> Client {
        Client::new(&self.url, Some(token.to_owned()))
    }

    /// The service's database (for moving its clock, and for checking
    /// what it stored). Writes while it runs go through SQLite's locking.
    pub fn db(&self) -> rusqlite::Connection {
        let c = rusqlite::Connection::open(self.dir.join("data/ngmon.sqlite")).unwrap();
        c.busy_timeout(Duration::from_secs(10)).unwrap();
        c
    }

    /// Runs one of its admin commands (`ngmon <args>`); its output and
    /// whether it succeeded.
    pub fn command(&self, args: &[&str]) -> (bool, String) {
        let out = Command::new(&self.bin)
            .arg("--config")
            .arg(self.dir.join("ngmon.toml"))
            .args(args)
            .current_dir(&self.dir)
            .output()
            .unwrap();
        let text = format!(
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        (out.status.success(), text)
    }

    /// The emails sent so far (outbox mode), oldest first.
    pub fn mails(&self) -> Vec<Value> {
        let mut names: Vec<PathBuf> = std::fs::read_dir(self.dir.join("outbox"))
            .map(|d| d.flatten().map(|e| e.path()).collect())
            .unwrap_or_default();
        names.sort();
        names
            .iter()
            .filter_map(|p| serde_json::from_slice(&std::fs::read(p).ok()?).ok())
            .collect()
    }

    /// The code in the last email to `email` for `purpose` (signup, reset).
    pub fn last_code(&self, email: &str, purpose: &str) -> Option<String> {
        self.mails()
            .into_iter()
            .rev()
            .find(|m| m["to"] == email && m["purpose"] == purpose)
            .and_then(|m| m["code"].as_str().map(str::to_owned))
    }

    /// A stored password opened with the service's key (secret.key):
    /// `sealed:` + base64(nonce ‖ ciphertext ‖ tag); empty stays empty.
    pub fn unseal(&self, stored: &str) -> String {
        use base64::Engine;
        if stored.is_empty() {
            return String::new();
        }
        let b64 = stored
            .strip_prefix("sealed:")
            .unwrap_or_else(|| panic!("not sealed: {stored}"));
        let key_text = std::fs::read_to_string(self.path("secret.key")).unwrap();
        let key = base64::engine::general_purpose::STANDARD.encode(
            base64::engine::general_purpose::STANDARD
                .decode(key_text.trim())
                .unwrap(),
        );
        let v = fakes::open_sealed_bytes(&key, b64);
        String::from_utf8(v).unwrap()
    }

    pub fn path(&self, p: impl AsRef<Path>) -> PathBuf {
        self.dir.join(p)
    }
}

impl Drop for Service {
    fn drop(&mut self) {
        self.stop();
        if std::env::var_os("NG_KEEP").is_none() {
            let _ = std::fs::remove_dir_all(&self.dir);
        }
    }
}

/// Waits up to `secs` for `f` to give something.
pub fn until<T>(what: &str, secs: u64, mut f: impl FnMut() -> Option<T>) -> T {
    let end = Instant::now() + Duration::from_secs(secs);
    loop {
        if let Some(v) = f() {
            return v;
        }
        assert!(Instant::now() < end, "no {what} within {secs} s");
        std::thread::sleep(Duration::from_millis(100));
    }
}

/// Milliseconds since 1970, as the service keeps time.
pub fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64
}

pub const MINUTE: i64 = 60_000;
pub const HOUR: i64 = 60 * MINUTE;
pub const DAY: i64 = 24 * HOUR;

/// NG Account helpers.
pub mod account {
    use super::*;

    /// An install's fields for signing in.
    pub fn install(id: &str) -> Value {
        json!({ "install_id": id, "device_name": format!("Phone {id}") })
    }

    fn with(mut a: Value, b: Value) -> Value {
        for (k, v) in b.as_object().unwrap() {
            a[k] = v.clone();
        }
        a
    }

    /// Signs up and verifies; the signed-in reply.
    #[track_caller]
    pub fn make(s: &Service, email: &str, password: &str, install_id: &str) -> Reply {
        let c = s
            .client()
            .from_address(&format!("10.0.{}.{}", rand::random::<u8>(), rand::random::<u8>()));
        c.post("/v1/account/signup", json!({ "email": email, "password": password }))
            .expect(202);
        let code = s
            .last_code(&email.trim().to_lowercase(), "signup")
            .expect("a sign-up code mailed");
        let r = c.post(
            "/v1/account/verify",
            with(json!({ "email": email, "code": code }), install(install_id)),
        );
        r.expect(200);
        r
    }

    #[track_caller]
    pub fn sign_in(s: &Service, email: &str, password: &str, install_id: &str) -> Reply {
        s.client().post(
            "/v1/account/signin",
            with(json!({ "email": email, "password": password }), install(install_id)),
        )
    }

    /// A signed-in client: (its client, the signed-in reply).
    pub fn signed_in(s: &Service, email: &str) -> (Client, Reply) {
        let r = make(s, email, "a good password", "install-1");
        (s.client_with(r["token"].as_str().unwrap()), r)
    }
}

/// Monitor sign-ups (devices) without NG Account.
pub mod device {
    use super::*;

    /// Registers an install; (its client, the reply).
    pub fn register(s: &Service, name: &str) -> (Client, Reply) {
        let c = s
            .client()
            .from_address(&format!("10.1.{}.{}", rand::random::<u8>(), rand::random::<u8>()));
        let r = c.post("/v1/register", json!({ "device_name": name }));
        r.expect(200);
        (s.client_with(r["token"].as_str().unwrap()), r)
    }
}

/// Monitoring a test TeamTalk server.
pub mod monitor {
    use super::*;

    /// The server's summary as its device lists it.
    pub fn summary(c: &Client, id: i64) -> Value {
        c.get("/v1/servers")["servers"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["id"] == id)
            .cloned()
            .unwrap_or(Value::Null)
    }

    /// Waits until the server's status is `status`.
    #[track_caller]
    pub fn wait_status(c: &Client, id: i64, status: &str, secs: u64) -> Value {
        until(&format!("server {id} {status}"), secs, || {
            let s = summary(c, id);
            (s["status"] == status).then_some(s)
        })
    }

    /// Adds `tt` monitored as `user`; waits until it's logged in.
    pub fn add(c: &Client, tt: &tt::Server, user: &str) -> i64 {
        let r = c.post("/v1/servers", tt.monitor_input(user));
        r.expect(201);
        let id = r["id"].as_i64().unwrap();
        wait_status(c, id, "logged_in", 20);
        id
    }

    /// Events of a server since `since`, oldest first.
    pub fn events(c: &Client, id: i64, since: i64) -> Vec<Value> {
        c.get(&format!("/v1/events?since={since}&server_id={id}&limit=1000"))["events"]
            .as_array()
            .cloned()
            .unwrap_or_default()
    }

    /// Waits for an event of `kind` (its `event.type`) on a server after
    /// `since`; returns the stored event.
    #[track_caller]
    pub fn wait_event(c: &Client, id: i64, since: i64, kind: &str, ok: impl Fn(&Value) -> bool) -> Value {
        until(&format!("a {kind} event"), 20, || {
            events(c, id, since)
                .into_iter()
                .find(|e| e["event"]["type"] == kind && ok(&e["event"]))
        })
    }

    pub fn last_seq(c: &Client) -> i64 {
        c.get("/v1/events?limit=1")["last_seq"].as_i64().unwrap()
    }
}
