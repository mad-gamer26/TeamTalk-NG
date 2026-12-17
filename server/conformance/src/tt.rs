//! A real TeamTalk server (BearWare's tt5srv from TeamTalk NG's SDK) and
//! people on it (TeamTalk NG's own client), so the Monitor is tested
//! against the real thing: logins, messages, kicks, bans, one-login
//! accounts, a server going away.

use std::net::{TcpListener, TcpStream, UdpSocket};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, Mutex, mpsc};
use std::time::{Duration, Instant};

pub use ttng_core::{Client, ConnectOptions, Event, MessageTarget, Snapshot};

/// Rights of an ordinary account (as TeamTalk NG's tests use): everything
/// a default user has, multiple logins included.
pub const USER_RIGHTS: u32 = 259591;
/// The right to log in more than once with the same account.
pub const MULTI_LOGIN: u32 = 1;

fn tt5srv() -> PathBuf {
    std::env::var_os("TTNG_SDK_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../sdk/linux"))
        .join("Server/tt5srv")
}

fn free_port() -> u16 {
    loop {
        let t = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = t.local_addr().unwrap().port();
        if UdpSocket::bind(("127.0.0.1", port)).is_ok() {
            return port;
        }
    }
}

/// An account on the test server.
#[derive(Clone)]
pub struct Account {
    pub username: String,
    pub password: String,
    pub admin: bool,
    pub rights: u32,
}

impl Account {
    pub fn user(name: &str) -> Account {
        Account {
            username: name.into(),
            password: format!("{name}-pw"),
            admin: false,
            rights: USER_RIGHTS,
        }
    }
    pub fn admin(name: &str) -> Account {
        Account {
            username: name.into(),
            password: format!("{name}-pw"),
            admin: true,
            rights: 0,
        }
    }
    /// An ordinary account that may log in only once at a time.
    pub fn single(name: &str) -> Account {
        Account {
            rights: USER_RIGHTS & !MULTI_LOGIN,
            ..Account::user(name)
        }
    }
}

pub struct Server {
    pub port: u16,
    dir: PathBuf,
    child: Option<Child>,
}

impl Server {
    /// admin, alice, bob, carol (passwords "<name>-pw"), plus `extra`.
    pub fn start(extra: &[Account]) -> Server {
        let mut accounts = vec![
            Account::admin("admin"),
            Account::user("alice"),
            Account::user("bob"),
            Account::user("carol"),
        ];
        accounts.extend_from_slice(extra);
        let port = free_port();
        let dir = std::env::temp_dir().join(format!("ng-conf-tt-{}-{port}", std::process::id()));
        std::fs::create_dir_all(dir.join("files")).unwrap();
        let users: String = accounts
            .iter()
            .map(|a| {
                format!(
                    "<user><username>{}</username><password>{}</password><user-type>{}</user-type><user-rights>{}</user-rights><note /><userdata>0</userdata><init-channel /><audiocodec-bps-limit>0</audiocodec-bps-limit><channel-operator /></user>",
                    a.username, a.password, if a.admin { 2 } else { 1 }, a.rights
                )
            })
            .collect();
        let xml = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<teamtalk version="5.2">
  <general>
    <server-name>Conformance</server-name><motd>Hello</motd>
    <max-users>100</max-users><auto-save>false</auto-save><bind-ip>127.0.0.1</bind-ip>
    <tcpport>{port}</tcpport><udpport>{port}</udpport><upnp>false</upnp>
    <login-attempts>0</login-attempts><max-logins-per-ipaddr>0</max-logins-per-ipaddr>
    <user-timeout>10</user-timeout><login-delay-msec>0</login-delay-msec>
  </general>
  <file-storage><files-root>files</files-root><max-diskusage>1000000000</max-diskusage><channel-diskquota>100000000</channel-diskquota></file-storage>
  <logging><server-log-maxsize>-1</server-log-maxsize></logging>
  <users>{users}</users>
</teamtalk>"#
        );
        std::fs::write(dir.join("tt5srv.xml"), xml).unwrap();
        let mut s = Server { port, dir, child: None };
        s.run();
        s
    }

    fn run(&mut self) {
        let child = Command::new(tt5srv())
            .args(["-nd", "-wd"])
            .arg(&self.dir)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("tt5srv starts (TTNG_SDK_DIR, or the repository's sdk/linux from scripts/fetch-sdk.sh linux)");
        self.child = Some(child);
        let end = Instant::now() + Duration::from_secs(10);
        while TcpStream::connect(("127.0.0.1", self.port)).is_err() {
            assert!(Instant::now() < end, "tt5srv didn't start listening");
            std::thread::sleep(Duration::from_millis(50));
        }
    }

    /// Gone, as a crash looks to clients.
    pub fn stop(&mut self) {
        if let Some(mut c) = self.child.take() {
            let _ = c.kill();
            let _ = c.wait();
        }
    }

    pub fn restart(&mut self) {
        self.stop();
        self.run();
    }

    /// Someone logged in as `user` (password "<user>-pw").
    pub fn person(&self, user: &str) -> Person {
        Person::logged_in(self, user, &format!("{user}-pw"))
    }

    /// The JSON the service takes for monitoring this server as `user`.
    pub fn monitor_input(&self, user: &str) -> serde_json::Value {
        serde_json::json!({
            "name": "Test server", "host": "127.0.0.1", "tcp_port": self.port,
            "nickname": format!("{user} (monitor)"), "username": user, "password": format!("{user}-pw"),
        })
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        self.stop();
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

/// A person on the test server, with everything they saw.
pub struct Person {
    pub client: Client,
    events: Mutex<mpsc::Receiver<Event>>,
    pub seen: Arc<Mutex<Vec<Event>>>,
}

impl Person {
    pub fn logged_in(server: &Server, user: &str, password: &str) -> Person {
        let (tx, rx) = mpsc::channel();
        let seen = Arc::new(Mutex::new(Vec::new()));
        let s = seen.clone();
        let tx = Mutex::new(tx);
        let client = Client::new(move |e: Event| {
            s.lock().unwrap().push(e.clone());
            let _ = tx.lock().unwrap().send(e);
        });
        client
            .connect(ConnectOptions {
                host: "127.0.0.1".into(),
                tcp_port: server.port,
                udp_port: server.port,
                encrypted: false,
                nickname: format!("{}{}", user[..1].to_uppercase(), &user[1..]),
                username: user.into(),
                password: password.into(),
                client_name: "Conformance".into(),
                join_channel: None,
                reconnect: false,
                encryption: None,
                web_login: None,
            })
            .expect("logs in");
        Person {
            client,
            events: Mutex::new(rx),
            seen,
        }
    }

    /// Waits up to 15 s for an event `pick` accepts.
    #[track_caller]
    pub fn wait_for<T>(&self, what: &str, mut pick: impl FnMut(&Event) -> Option<T>) -> T {
        let end = Instant::now() + Duration::from_secs(15);
        let rx = self.events.lock().unwrap();
        loop {
            let left = end.saturating_duration_since(Instant::now());
            match rx.recv_timeout(left) {
                Ok(e) => {
                    if let Some(v) = pick(&e) {
                        return v;
                    }
                }
                Err(_) => panic!("no {what} within 15 s; seen {:#?}", self.seen.lock().unwrap()),
            }
        }
    }

    pub fn snapshot(&self) -> Snapshot {
        self.client.snapshot()
    }

    /// Someone's user ID, as this person sees them.
    pub fn user_id(&self, username: &str) -> Option<i32> {
        self.snapshot()
            .users
            .iter()
            .find(|u| u.username == username)
            .map(|u| u.id)
    }

    pub fn say_to(&self, user_id: i32, text: &str) {
        self.client.send_message(MessageTarget::User(user_id), text).unwrap();
    }

    pub fn say_in_channel(&self, text: &str) {
        let id = self.snapshot().my_channel_id;
        self.client.send_message(MessageTarget::Channel(id), text).unwrap();
    }

    pub fn join(&self, path: &str) {
        self.client.join_channel_path(path, "").unwrap();
    }

    pub fn leave(&self) {
        let _ = self.client.disconnect();
    }
}
