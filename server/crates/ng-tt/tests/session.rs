//! A session against a scripted fake TeamTalk server: logging in, what's
//! sent after, commands and their replies, pings, losing the server and
//! retrying, being displaced and held, stopping, and refused addresses
//! (docs/spec.md "TeamTalk sessions").

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use ng_tt::conn::{self, CommandError, Login, Presence, Sink, Target};
use ng_tt::line::Line;
use ng_tt::state::ConnectionStatus;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};

#[derive(Default)]
struct Seen {
    statuses: Mutex<Vec<(ConnectionStatus, Option<String>)>>,
    lines: Mutex<Vec<Line>>,
}

impl Sink for Seen {
    fn status(&self, status: ConnectionStatus, reason: Option<String>) {
        self.statuses.lock().unwrap().push((status, reason));
    }
    fn line(&self, line: &Line) {
        self.lines.lock().unwrap().push(line.clone());
    }
}

impl Seen {
    fn has(&self, status: ConnectionStatus) -> bool {
        self.statuses.lock().unwrap().iter().any(|(s, _)| *s == status)
    }
    fn last(&self) -> Option<(ConnectionStatus, Option<String>)> {
        self.statuses.lock().unwrap().last().cloned()
    }
}

async fn wait(what: &str, secs: u64, mut ok: impl FnMut() -> bool) {
    let end = Instant::now() + Duration::from_secs(secs);
    while !ok() {
        assert!(Instant::now() < end, "no {what} within {secs} s");
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
}

fn login() -> Login {
    Login {
        nickname: "Mon".into(),
        username: "mon".into(),
        password: "pw".into(),
        client_name: "TeamTalk NG Monitor".into(),
        status_msg: String::new(),
        status_mode: 0,
        channel: String::new(),
        channel_password: String::new(),
    }
}

/// One accepted connection of the fake server.
struct Conn {
    read: BufReader<tokio::io::ReadHalf<TcpStream>>,
    write: tokio::io::WriteHalf<TcpStream>,
}

impl Conn {
    async fn send(&mut self, text: &str) {
        for l in text.lines().map(str::trim).filter(|l| !l.is_empty()) {
            self.write.write_all(format!("{l}\r\n").as_bytes()).await.unwrap();
        }
    }
    /// The next line the client sent, skipping pings.
    async fn next(&mut self) -> Line {
        loop {
            let mut s = String::new();
            let n = tokio::time::timeout(Duration::from_secs(10), self.read.read_line(&mut s))
                .await
                .expect("the client sent something")
                .unwrap();
            assert!(n > 0, "the client closed");
            if s.trim() == "ping" {
                continue;
            }
            return Line::parse(&s).unwrap();
        }
    }
    /// Greets and accepts the login (listing a Lobby channel).
    async fn welcome(&mut self, me: i64) -> Line {
        self.send(&format!("teamtalk userid={me} usertimeout=60 protocol=\"5.14\""))
            .await;
        let login = self.next().await;
        let id = login.int("id").unwrap();
        self.send(&format!(
            "begin id={id}\naccepted userid={me} nickname=\"Mon\" username=\"mon\" usertype=1\naddchannel chanid=1 parentid=0 name=\"\" channel=\"/\"\naddchannel chanid=2 parentid=1 name=\"Lobby\" channel=\"/Lobby/\"\nloggedin userid={me} nickname=\"Mon\"\nok\nend id={id}"
        ))
        .await;
        login
    }
}

struct FakeServer {
    listener: TcpListener,
    port: u16,
}

impl FakeServer {
    async fn start() -> FakeServer {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        FakeServer { listener, port }
    }
    async fn accept(&self) -> Conn {
        let (s, _) = tokio::time::timeout(Duration::from_secs(15), self.listener.accept())
            .await
            .expect("the client connected")
            .unwrap();
        let (r, w) = tokio::io::split(s);
        Conn {
            read: BufReader::new(r),
            write: w,
        }
    }
    fn target(&self) -> Target {
        Target {
            host: "127.0.0.1".into(),
            tcp_port: self.port,
            encrypted: false,
            allow_private: true,
        }
    }
}

#[tokio::test]
async fn logging_in() {
    let server = FakeServer::start().await;
    let seen = Arc::new(Seen::default());
    let _h = conn::spawn(server.target(), login(), seen.clone());
    let mut c = server.accept().await;
    let l = c.welcome(3).await;
    assert_eq!(l.name, "login");
    assert_eq!(
        (l.str("nickname"), l.str("username"), l.str("password")),
        (Some("Mon"), Some("mon"), Some("pw"))
    );
    assert_eq!(
        (l.str("clientname"), l.str("version"), l.str("protocol")),
        (Some("TeamTalk NG Monitor"), Some("5.22.0"), Some("5.14"))
    );
    assert_eq!(l.int("id"), Some(1));
    wait("logged in", 5, || seen.has(ConnectionStatus::LoggedIn)).await;
    let s: Vec<ConnectionStatus> = seen.statuses.lock().unwrap().iter().map(|(s, _)| *s).collect();
    assert_eq!(
        s,
        [
            ConnectionStatus::Connecting,
            ConnectionStatus::Connected,
            ConnectionStatus::LoggedIn
        ]
    );
    assert!(
        seen.lines.lock().unwrap().iter().any(|l| l.name == "teamtalk"),
        "every line goes to the sink"
    );
}

#[tokio::test]
async fn after_logging_in_status_and_channel() {
    let server = FakeServer::start().await;
    let seen = Arc::new(Seen::default());
    let mut l = login();
    l.status_msg = "Watching".into();
    l.status_mode = 256;
    l.channel = "lobby".into();
    l.channel_password = "sesame".into();
    let _h = conn::spawn(server.target(), l, seen.clone());
    let mut c = server.accept().await;
    c.welcome(3).await;
    let status = c.next().await;
    assert_eq!(
        (status.name.as_str(), status.int("statusmode"), status.str("statusmsg")),
        ("changestatus", Some(256), Some("Watching"))
    );
    let join = c.next().await;
    assert_eq!(
        (join.name.as_str(), join.int("chanid"), join.str("password")),
        ("join", Some(2), Some("sesame"))
    );
}

#[tokio::test]
async fn a_missing_channel_is_skipped() {
    let server = FakeServer::start().await;
    let seen = Arc::new(Seen::default());
    let mut l = login();
    l.channel = "/Nowhere/".into();
    let h = conn::spawn(server.target(), l, seen.clone());
    let mut c = server.accept().await;
    c.welcome(3).await;
    wait("logged in", 5, || seen.has(ConnectionStatus::LoggedIn)).await;
    // The next thing sent is our command, not a join.
    let hc = h.clone();
    let task = tokio::spawn(async move { hc.command(Line::new("querystats")).await });
    let l = c.next().await;
    assert_eq!(l.name, "querystats");
    c.send(&format!("begin id={0}\nok\nend id={0}", l.int("id").unwrap()))
        .await;
    task.await.unwrap().unwrap();
}

#[tokio::test]
async fn commands_and_their_replies() {
    let server = FakeServer::start().await;
    let seen = Arc::new(Seen::default());
    let h = conn::spawn(server.target(), login(), seen.clone());
    let mut c = server.accept().await;
    // Greeted but not logged in yet: commands are refused at once.
    c.send("teamtalk userid=3 usertimeout=60").await;
    let l = c.next().await;
    assert_eq!(h.command(Line::new("x")).await, Err(CommandError::NotConnected));
    c.send(&format!("begin id={0}\nok\nend id={0}", l.int("id").unwrap()))
        .await;
    wait("logged in", 5, || seen.has(ConnectionStatus::LoggedIn)).await;
    let hc = h.clone();
    let ok = tokio::spawn(async move { hc.command(Line::new("listaccounts")).await });
    let l = c.next().await;
    let id = l.int("id").unwrap();
    assert!(id >= 2, "ids go up after the login's");
    c.send(&format!(
        "begin id={id}\nuseraccount username=\"a\"\nuseraccount username=\"b\"\nok\nend id={id}"
    ))
    .await;
    let lines = ok.await.unwrap().unwrap();
    let names: Vec<&str> = lines.iter().map(|l| l.name.as_str()).collect();
    assert_eq!(names, ["useraccount", "useraccount", "ok"]);
    let hc = h.clone();
    let bad = tokio::spawn(async move { hc.command(Line::new("kick").with("userid", 9)).await });
    let l = c.next().await;
    let id = l.int("id").unwrap();
    c.send(&format!(
        "begin id={id}\nerror number=3005 message=\"Not authorized\"\nend id={id}"
    ))
    .await;
    assert_eq!(
        bad.await.unwrap(),
        Err(CommandError::Server {
            number: 3005,
            message: "Not authorized".into()
        })
    );
}

#[tokio::test]
async fn a_refused_login_waits_five_minutes() {
    let server = FakeServer::start().await;
    let seen = Arc::new(Seen::default());
    let _h = conn::spawn(server.target(), login(), seen.clone());
    let mut c = server.accept().await;
    c.send("teamtalk userid=3 usertimeout=60").await;
    let l = c.next().await;
    let id = l.int("id").unwrap();
    c.send(&format!(
        "begin id={id}\nerror number=2001 message=\"Invalid username or password\"\nend id={id}"
    ))
    .await;
    wait("login failed", 5, || seen.has(ConnectionStatus::LoginFailed)).await;
    assert_eq!(
        seen.last(),
        Some((
            ConnectionStatus::LoginFailed,
            Some("Invalid username or password".into())
        ))
    );
    let again = tokio::time::timeout(Duration::from_secs(4), server.listener.accept()).await;
    assert!(again.is_err(), "no new try within seconds");
}

#[tokio::test]
async fn a_lost_server_is_retried_after_two_seconds() {
    let server = FakeServer::start().await;
    let seen = Arc::new(Seen::default());
    let _h = conn::spawn(server.target(), login(), seen.clone());
    let mut c = server.accept().await;
    c.welcome(3).await;
    wait("logged in", 5, || seen.has(ConnectionStatus::LoggedIn)).await;
    drop(c);
    wait("disconnected", 5, || {
        seen.last().is_some_and(|(s, _)| s == ConnectionStatus::Disconnected)
    })
    .await;
    assert_eq!(
        seen.last().unwrap().1.as_deref(),
        Some("The server closed the connection")
    );
    let t = Instant::now();
    let _c2 = server.accept().await;
    let waited = t.elapsed();
    assert!(
        waited >= Duration::from_millis(1500) && waited < Duration::from_secs(5),
        "{waited:?}"
    );
}

#[tokio::test]
async fn displaced_by_another_login_waits_two_minutes() {
    let server = FakeServer::start().await;
    let seen = Arc::new(Seen::default());
    let _h = conn::spawn(server.target(), login(), seen.clone());
    let mut c = server.accept().await;
    c.welcome(3).await;
    wait("logged in", 5, || seen.has(ConnectionStatus::LoggedIn)).await;
    c.send("kicked kickerid=0 chanid=0\nloggedout").await;
    wait("stepped aside", 5, || seen.has(ConnectionStatus::SteppedAside)).await;
    assert_eq!(
        seen.last().unwrap().1.as_deref(),
        Some("Someone logged in with the same account, so the monitor stepped aside. It tries again in 2 minutes.")
    );
}

#[tokio::test]
async fn held_it_waits_for_the_owner_to_leave() {
    let server = FakeServer::start().await;
    let seen = Arc::new(Seen::default());
    let h = conn::spawn(server.target(), login(), seen.clone());
    let mut c = server.accept().await;
    c.welcome(3).await;
    wait("logged in", 5, || seen.has(ConnectionStatus::LoggedIn)).await;
    h.hold(true);
    c.send("kicked kickerid=0 chanid=0\nloggedout").await;
    wait("stepped aside", 5, || seen.has(ConnectionStatus::SteppedAside)).await;
    assert_eq!(
        seen.last().unwrap().1.as_deref(),
        Some(
            "You're connected to this server with the same account, so the monitor stepped aside. It logs in again when you disconnect."
        )
    );
    assert!(
        tokio::time::timeout(Duration::from_secs(3), server.listener.accept())
            .await
            .is_err(),
        "it waits while held"
    );
    h.hold(false);
    let _c2 = server.accept().await;
}

#[tokio::test]
async fn a_logout_by_the_server_isnt_displacement() {
    let server = FakeServer::start().await;
    let seen = Arc::new(Seen::default());
    let _h = conn::spawn(server.target(), login(), seen.clone());
    let mut c = server.accept().await;
    c.welcome(3).await;
    wait("logged in", 5, || seen.has(ConnectionStatus::LoggedIn)).await;
    c.send("kicked kickerid=5 chanid=0\nloggedout").await;
    wait("disconnected", 5, || {
        seen.last().is_some_and(|(s, _)| s == ConnectionStatus::Disconnected)
    })
    .await;
    assert_eq!(seen.last().unwrap().1.as_deref(), Some("Logged out by the server"));
}

#[tokio::test]
async fn stopping_says_quit() {
    let server = FakeServer::start().await;
    let seen = Arc::new(Seen::default());
    let h = conn::spawn(server.target(), login(), seen.clone());
    let mut c = server.accept().await;
    c.welcome(3).await;
    wait("logged in", 5, || seen.has(ConnectionStatus::LoggedIn)).await;
    h.stop();
    assert_eq!(c.next().await.name, "quit");
    wait("stopped", 5, || {
        seen.last() == Some((ConnectionStatus::Disconnected, Some("Stopped".into())))
    })
    .await;
}

#[tokio::test]
async fn presence_changes_are_sent_at_once() {
    let server = FakeServer::start().await;
    let seen = Arc::new(Seen::default());
    let h = conn::spawn(server.target(), login(), seen.clone());
    let mut c = server.accept().await;
    c.welcome(3).await;
    wait("logged in", 5, || seen.has(ConnectionStatus::LoggedIn)).await;
    h.set_presence(Presence {
        nickname: "New".into(),
        status_mode: 256,
        status_msg: "Away".into(),
    });
    let a = c.next().await;
    assert_eq!((a.name.as_str(), a.str("nickname")), ("changenick", Some("New")));
    // One at a time: the next after the server's answer.
    c.send(&format!("begin id={0}\nok\nend id={0}", a.int("id").unwrap()))
        .await;
    let b = c.next().await;
    assert_eq!(
        (b.name.as_str(), b.int("statusmode"), b.str("statusmsg")),
        ("changestatus", Some(256), Some("Away"))
    );
    // The same again: nothing sent.
    h.set_presence(Presence {
        nickname: "New".into(),
        status_mode: 256,
        status_msg: "Away".into(),
    });
    // Later logins use it.
    drop(c);
    let mut c2 = server.accept().await;
    let l = c2.welcome(3).await;
    assert_eq!(l.str("nickname"), Some("New"));
}

#[tokio::test]
async fn pings_come_within_five_seconds() {
    let server = FakeServer::start().await;
    let seen = Arc::new(Seen::default());
    let _h = conn::spawn(server.target(), login(), seen.clone());
    let c = server.accept().await;
    let Conn { mut read, mut write } = c;
    write.write_all(b"teamtalk userid=3 usertimeout=60\r\n").await.unwrap();
    let mut got_ping = false;
    let end = Instant::now() + Duration::from_secs(8);
    while Instant::now() < end && !got_ping {
        let mut s = String::new();
        if let Ok(Ok(n)) = tokio::time::timeout(Duration::from_secs(1), read.read_line(&mut s)).await {
            if n > 0 && s.trim() == "ping" {
                got_ping = true;
            }
            if s.starts_with("login") {
                let id = Line::parse(&s).unwrap().int("id").unwrap();
                write
                    .write_all(format!("begin id={id}\r\nok\r\nend id={id}\r\n").as_bytes())
                    .await
                    .unwrap();
            }
        }
    }
    assert!(got_ping);
}

#[test]
fn ping_intervals_follow_the_user_timeout() {
    use conn::ping_interval as p;
    assert_eq!(p(1), Duration::from_secs_f64(0.3));
    assert_eq!(p(0), Duration::from_secs_f64(0.3));
    assert_eq!(p(10), Duration::from_secs_f64(2.5));
    assert_eq!(p(30), Duration::from_secs_f64(9.375));
    assert_eq!(p(60), Duration::from_secs(30));
    assert_eq!(p(90), Duration::from_secs_f64(56.25));
    assert_eq!(p(120), Duration::from_secs(90));
}

#[tokio::test]
async fn private_addresses_unless_allowed() {
    let t = |host: &str, allow: bool| Target {
        host: host.into(),
        tcp_port: 10333,
        encrypted: false,
        allow_private: allow,
    };
    for host in [
        "127.0.0.1",
        "10.1.2.3",
        "172.16.0.1",
        "192.168.0.1",
        "169.254.0.1",
        "100.64.1.1",
        "0.0.0.0",
        "::1",
        "fd00::1",
        "fe80::1",
        "::ffff:127.0.0.1",
        "198.18.0.1",
        "240.0.0.1",
    ] {
        let e = conn::resolve(&t(host, false)).await.unwrap_err().to_string();
        assert!(
            e.ends_with("is a private or local address; the monitor can only reach servers on the internet"),
            "{host}: {e}"
        );
        assert!(conn::resolve(&t(host, true)).await.is_ok(), "{host} allowed");
    }
    for host in ["8.8.8.8", "1.1.1.1", "2606:4700:4700::1111"] {
        assert!(conn::is_public(host.parse().unwrap()), "{host}");
    }
    let e = conn::resolve(&t("no-such-host.invalid", false))
        .await
        .unwrap_err()
        .to_string();
    assert!(e.contains("no-such-host.invalid"), "{e}");
}

#[tokio::test]
async fn a_line_over_a_megabyte_loses_the_connection() {
    let server = FakeServer::start().await;
    let seen = Arc::new(Seen::default());
    let _h = conn::spawn(server.target(), login(), seen.clone());
    let mut c = server.accept().await;
    c.welcome(3).await;
    wait("logged in", 5, || seen.has(ConnectionStatus::LoggedIn)).await;
    let big = format!("serverupdate motd=\"{}\"\r\n", "x".repeat(1 << 20));
    c.write.write_all(big.as_bytes()).await.unwrap();
    wait("lost", 5, || {
        seen.last().is_some_and(|(s, _)| s == ConnectionStatus::Disconnected)
    })
    .await;
    assert!(seen.last().unwrap().1.unwrap().contains("line too long"));
}
