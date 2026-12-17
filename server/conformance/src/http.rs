//! Requests to the service, and what came back.

use std::time::Duration;

use serde_json::Value;

/// One reply: its status, headers, body as JSON (Null when it isn't) and
/// the raw bytes.
#[derive(Debug, Clone)]
pub struct Reply {
    pub status: u16,
    pub json: Value,
    pub bytes: Vec<u8>,
    pub headers: reqwest::header::HeaderMap,
}

impl Reply {
    /// The error text (`{"error": …}`).
    pub fn error(&self) -> &str {
        self.json["error"].as_str().unwrap_or("")
    }

    pub fn header(&self, name: &str) -> String {
        self.headers
            .get(name)
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_owned()
    }

    /// Fails the test unless the status is `status` (with the reply shown).
    #[track_caller]
    pub fn expect(&self, status: u16) -> &Self {
        assert_eq!(
            self.status,
            status,
            "status of {self:?} (body {})",
            String::from_utf8_lossy(&self.bytes)
        );
        self
    }

    /// Fails unless it's an error with this status and text.
    #[track_caller]
    pub fn expect_error(&self, status: u16, text: &str) {
        assert_eq!(
            (self.status, self.error()),
            (status, text),
            "reply {}",
            String::from_utf8_lossy(&self.bytes)
        );
    }
}

impl std::ops::Index<&str> for Reply {
    type Output = Value;
    fn index(&self, k: &str) -> &Value {
        &self.json[k]
    }
}

#[derive(Clone)]
pub struct Client {
    pub base: String,
    pub token: Option<String>,
    http: reqwest::blocking::Client,
    /// Sent as X-Real-IP (the service trusts it from loopback, as behind
    /// nginx): a different "network" per test client.
    pub address: Option<String>,
}

impl Client {
    pub fn new(base: &str, token: Option<String>) -> Client {
        Client {
            base: base.to_owned(),
            token,
            http: reqwest::blocking::Client::builder()
                .timeout(Duration::from_secs(60))
                .build()
                .unwrap(),
            address: None,
        }
    }

    pub fn with_token(&self, token: &str) -> Client {
        Client {
            token: Some(token.to_owned()),
            ..self.clone()
        }
    }

    pub fn from_address(&self, ip: &str) -> Client {
        Client {
            address: Some(ip.to_owned()),
            ..self.clone()
        }
    }

    fn send(&self, method: &str, path: &str, body: Option<Body>) -> Reply {
        let url = format!("{}{path}", self.base);
        let mut r = self.http.request(method.parse().unwrap(), url);
        if let Some(t) = &self.token {
            r = r.bearer_auth(t);
        }
        if let Some(a) = &self.address {
            r = r.header("X-Real-IP", a);
        }
        r = match body {
            Some(Body::Json(v)) => r.json(&v),
            Some(Body::Raw(bytes, kind)) => r.header("Content-Type", kind).body(bytes),
            None => r,
        };
        let res = r.send().unwrap_or_else(|e| panic!("{method} {path}: {e}"));
        let status = res.status().as_u16();
        let headers = res.headers().clone();
        let bytes = res.bytes().map(|b| b.to_vec()).unwrap_or_default();
        let json = serde_json::from_slice(&bytes).unwrap_or(Value::Null);
        Reply {
            status,
            json,
            bytes,
            headers,
        }
    }

    pub fn get(&self, path: &str) -> Reply {
        self.send("GET", path, None)
    }
    pub fn delete(&self, path: &str) -> Reply {
        self.send("DELETE", path, None)
    }
    pub fn post(&self, path: &str, body: Value) -> Reply {
        self.send("POST", path, Some(Body::Json(body)))
    }
    pub fn post_empty(&self, path: &str) -> Reply {
        self.send("POST", path, None)
    }
    pub fn put(&self, path: &str, body: Value) -> Reply {
        self.send("PUT", path, Some(Body::Json(body)))
    }
    pub fn patch(&self, path: &str, body: Value) -> Reply {
        self.send("PATCH", path, Some(Body::Json(body)))
    }
    pub fn delete_json(&self, path: &str, body: Value) -> Reply {
        self.send("DELETE", path, Some(Body::Json(body)))
    }
    /// Raw bytes with a content type (bad JSON, sound files).
    pub fn raw(&self, method: &str, path: &str, bytes: Vec<u8>, kind: &str) -> Reply {
        self.send(method, path, Some(Body::Raw(bytes, kind.to_owned())))
    }

    /// The WebSocket, with this client's token.
    pub fn websocket(&self, query: &str) -> crate::http::Socket {
        let url = format!("{}/v1/ws{query}", self.base.replacen("http", "ws", 1));
        let mut req = tungstenite::client::IntoClientRequest::into_client_request(url).unwrap();
        if let Some(t) = &self.token {
            req.headers_mut()
                .insert("Authorization", format!("Bearer {t}").parse().unwrap());
        }
        let (ws, _) = tungstenite::connect(req).expect("the WebSocket opens");
        if let tungstenite::stream::MaybeTlsStream::Plain(s) = ws.get_ref() {
            s.set_read_timeout(Some(Duration::from_millis(200))).unwrap();
        }
        Socket { ws }
    }

    /// The WebSocket's HTTP status when it's refused (no upgrade).
    pub fn websocket_refused(&self, query: &str) -> u16 {
        let url = format!("{}/v1/ws{query}", self.base.replacen("http", "ws", 1));
        let mut req = tungstenite::client::IntoClientRequest::into_client_request(url).unwrap();
        if let Some(t) = &self.token {
            req.headers_mut()
                .insert("Authorization", format!("Bearer {t}").parse().unwrap());
        }
        match tungstenite::connect(req) {
            Err(tungstenite::Error::Http(r)) => r.status().as_u16(),
            Ok(_) => 101,
            Err(e) => panic!("{e}"),
        }
    }
}

enum Body {
    Json(Value),
    Raw(Vec<u8>, String),
}

pub struct Socket {
    ws: tungstenite::WebSocket<tungstenite::stream::MaybeTlsStream<std::net::TcpStream>>,
}

impl Socket {
    /// The next JSON message within `secs`, or None.
    pub fn next(&mut self, secs: u64) -> Option<Value> {
        let end = std::time::Instant::now() + Duration::from_secs(secs);
        while std::time::Instant::now() < end {
            match self.ws.read() {
                Ok(tungstenite::Message::Text(t)) => return serde_json::from_str(&t).ok(),
                Ok(_) => {}
                Err(tungstenite::Error::Io(e))
                    if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut) => {}
                Err(_) => return None,
            }
        }
        None
    }

    /// Messages until one `ok` accepts (others skipped), within `secs`.
    #[track_caller]
    pub fn until(&mut self, secs: u64, what: &str, ok: impl Fn(&Value) -> bool) -> Value {
        let end = std::time::Instant::now() + Duration::from_secs(secs);
        let mut seen = Vec::new();
        while std::time::Instant::now() < end {
            if let Some(m) = self.next(1) {
                if ok(&m) {
                    return m;
                }
                seen.push(m);
            }
        }
        panic!("no {what} within {secs} s; got {seen:#?}");
    }

    pub fn send_text(&mut self, t: &str) {
        self.ws.send(tungstenite::Message::Text(t.into())).unwrap();
    }

    /// Whether the socket is still open after `secs` (reading as it goes).
    pub fn closed_within(&mut self, secs: u64) -> bool {
        let end = std::time::Instant::now() + Duration::from_secs(secs);
        while std::time::Instant::now() < end {
            match self.ws.read() {
                Ok(_) => {}
                Err(tungstenite::Error::Io(e))
                    if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut) => {}
                Err(_) => return true,
            }
        }
        false
    }
}
