//! A live connection to the Monitor's events: what was missed since a given
//! point, `ready`, then each event as it happens (the same messages as the
//! hosted Monitor's WebSocket).

use std::io::ErrorKind;
use std::time::{Duration, Instant};

use serde_json::Value;
use tungstenite::Message;
use tungstenite::stream::MaybeTlsStream;

use crate::tunnel::Conn;

/// How long a read waits before saying "nothing yet".
const POLL: Duration = Duration::from_secs(2);
/// Silence this long (the Monitor or relay pings every 25 s): gone.
const DEAD: Duration = Duration::from_secs(70);

pub struct EventStream {
    conn: Conn,
    last_heard: Instant,
}

impl EventStream {
    pub(crate) fn new(conn: Conn) -> EventStream {
        let tcp = match conn.ws.get_ref() {
            MaybeTlsStream::Plain(t) => Some(t),
            MaybeTlsStream::Rustls(t) => Some(t.get_ref()),
            _ => None,
        };
        if let Some(t) = tcp {
            let _ = t.set_read_timeout(Some(POLL));
        }
        EventStream { conn, last_heard: Instant::now() }
    }

    /// The next message, waiting a moment at most (`Ok(None)`: nothing yet).
    /// `Err`: the connection is gone, and why.
    pub fn receive(&mut self) -> Result<Option<Value>, String> {
        let bytes = match self.conn.ws.read() {
            Ok(Message::Binary(b)) => b.to_vec(),
            Ok(Message::Close(_)) => return Err("Your Monitor closed the connection.".into()),
            Ok(_) => {
                self.last_heard = Instant::now();
                return Ok(None);
            }
            Err(tungstenite::Error::Io(e)) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => {
                if self.last_heard.elapsed() > DEAD {
                    return Err("Your Monitor stopped answering.".into());
                }
                return Ok(None);
            }
            Err(e) => return Err(e.to_string()),
        };
        self.last_heard = Instant::now();
        let Some(opened) = self.conn.channel.open(&bytes).map_err(|e| e.to_string())? else {
            return Ok(None);
        };
        let v: Value = serde_json::from_slice(&opened).map_err(|e| e.to_string())?;
        // The subscription's own answer, or its stream's messages.
        if v.get("stream").is_none() {
            if v["status"].as_u64().is_some_and(|s| s >= 400) {
                return Err(v["body"]["error"].as_str().unwrap_or("Your Monitor refused that.").into());
            }
            return Ok(None);
        }
        Ok(Some(v["message"].clone()))
    }
}

impl Drop for EventStream {
    fn drop(&mut self) {
        let _ = self.conn.ws.close(None);
    }
}
