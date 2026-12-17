//! Fake Apple (APNs) and Google (FCM, with its OAuth token endpoint)
//! services: they record every request and answer as a test says (the
//! default is success), so tests see exactly what would reach the phones.

use std::path::PathBuf;
use std::process::Command;
use std::sync::{Arc, Mutex};

use serde_json::{Value, json};

/// One request a fake got.
#[derive(Debug, Clone)]
pub struct Got {
    pub method: String,
    pub path: String,
    pub headers: Vec<(String, String)>,
    pub body: Value,
    pub raw: String,
}

impl Got {
    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .iter()
            .find(|(k, _)| k.eq_ignore_ascii_case(name))
            .map(|(_, v)| v.as_str())
    }
}

/// How a fake answers the next requests to a path containing `path`.
#[derive(Debug, Clone)]
pub struct Answer {
    pub path: String,
    pub status: u16,
    pub body: String,
}

#[derive(Default)]
struct State {
    got: Vec<Got>,
    answers: Vec<Answer>,
}

/// One fake HTTP service on a free port.
#[derive(Clone)]
pub struct Fake {
    pub port: u16,
    state: Arc<Mutex<State>>,
}

impl Fake {
    pub fn start(default: impl Fn(&Got) -> (u16, String) + Send + 'static) -> Fake {
        let server = tiny_http::Server::http("127.0.0.1:0").unwrap();
        let port = server.server_addr().to_ip().unwrap().port();
        let state = Arc::new(Mutex::new(State::default()));
        let st = state.clone();
        std::thread::spawn(move || {
            for mut req in server.incoming_requests() {
                let mut raw = String::new();
                let _ = req.as_reader().read_to_string(&mut raw);
                let got = Got {
                    method: req.method().to_string(),
                    path: req.url().to_owned(),
                    headers: req
                        .headers()
                        .iter()
                        .map(|h| (h.field.to_string(), h.value.to_string()))
                        .collect(),
                    body: serde_json::from_str(&raw).unwrap_or(Value::Null),
                    raw,
                };
                let (status, body) = {
                    let mut s = st.lock().unwrap();
                    s.got.push(got.clone());
                    match s.answers.iter().position(|a| got.path.contains(&a.path)) {
                        Some(i) => {
                            let a = s.answers.remove(i);
                            (a.status, a.body)
                        }
                        None => default(&got),
                    }
                };
                let _ = req.respond(tiny_http::Response::from_string(body).with_status_code(status));
            }
        });
        Fake { port, state }
    }

    pub fn url(&self) -> String {
        format!("http://127.0.0.1:{}", self.port)
    }

    /// Every request so far.
    pub fn got(&self) -> Vec<Got> {
        self.state.lock().unwrap().got.clone()
    }

    pub fn clear(&self) {
        self.state.lock().unwrap().got.clear();
    }

    /// The next request to a path containing `path` gets this answer.
    pub fn answer_next(&self, path: &str, status: u16, body: &str) {
        self.state.lock().unwrap().answers.push(Answer {
            path: path.into(),
            status,
            body: body.into(),
        });
    }
}

/// The push fakes with keys the service can load.
#[derive(Clone)]
pub struct PushFakes {
    pub apns: Fake,
    pub fcm: Fake,
    pub oauth: Fake,
    pub apns_key: PathBuf,
    pub fcm_account: PathBuf,
}

impl PushFakes {
    pub fn start() -> PushFakes {
        let dir = std::env::temp_dir().join(format!("ng-conf-keys-{}-{}", std::process::id(), rand::random::<u64>()));
        std::fs::create_dir_all(&dir).unwrap();
        let apns_key = dir.join("apns.p8");
        openssl(
            &[
                "genpkey",
                "-algorithm",
                "EC",
                "-pkeyopt",
                "ec_paramgen_curve:P-256",
                "-out",
            ],
            &apns_key,
        );
        let rsa = dir.join("fcm.pem");
        openssl(
            &[
                "genpkey",
                "-algorithm",
                "RSA",
                "-pkeyopt",
                "rsa_keygen_bits:2048",
                "-out",
            ],
            &rsa,
        );
        let oauth = Fake::start(|_| {
            (
                200,
                json!({ "access_token": "fake-access", "expires_in": 3600, "token_type": "Bearer" }).to_string(),
            )
        });
        let fcm_account = dir.join("firebase.json");
        std::fs::write(
            &fcm_account,
            json!({
                "type": "service_account",
                "project_id": "test-project",
                "private_key": std::fs::read_to_string(&rsa).unwrap(),
                "client_email": "push@test-project.iam.gserviceaccount.com",
                "token_uri": format!("{}/token", oauth.url()),
            })
            .to_string(),
        )
        .unwrap();
        PushFakes {
            apns: Fake::start(|_| (200, String::new())),
            fcm: Fake::start(|_| (200, json!({ "name": "projects/test-project/messages/1" }).to_string())),
            oauth,
            apns_key,
            fcm_account,
        }
    }

    pub fn apns_url(&self) -> String {
        self.apns.url()
    }

    pub fn fcm_url(&self) -> String {
        self.fcm.url()
    }

    /// The pushes Apple got (`POST /3/device/{token}`).
    pub fn apple(&self) -> Vec<Got> {
        self.apns
            .got()
            .into_iter()
            .filter(|g| g.path.starts_with("/3/device/"))
            .collect()
    }

    /// The messages Google got.
    pub fn google(&self) -> Vec<Got> {
        self.fcm
            .got()
            .into_iter()
            .filter(|g| g.path.contains("/messages:send"))
            .collect()
    }
}

fn openssl(args: &[&str], out: &PathBuf) {
    let ok = Command::new("openssl")
        .args(args)
        .arg(out)
        .output()
        .map(|o| o.status.success())
        .unwrap_or(false);
    assert!(ok, "openssl {args:?} failed");
}

/// Opens a sealed notification (base64 of nonce, ciphertext and tag) with a
/// device's push key (base64).
pub fn open_sealed(push_key_b64: &str, sealed: &str) -> Value {
    serde_json::from_slice(&open_sealed_bytes(push_key_b64, sealed)).unwrap()
}

/// What a seal holds, as bytes.
pub fn open_sealed_bytes(push_key_b64: &str, sealed: &str) -> Vec<u8> {
    use base64::Engine;
    use base64::engine::general_purpose::STANDARD;
    use chacha20poly1305::aead::{Aead, KeyInit};
    let key = STANDARD.decode(push_key_b64).unwrap();
    let bytes = STANDARD.decode(sealed).unwrap();
    let cipher = chacha20poly1305::ChaCha20Poly1305::new(chacha20poly1305::Key::from_slice(&key));
    cipher
        .decrypt(chacha20poly1305::Nonce::from_slice(&bytes[..12]), &bytes[12..])
        .expect("the seal opens with the key")
}
