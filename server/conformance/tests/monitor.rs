//! The Monitor on a real TeamTalk server: logging in, what it sees, events,
//! private conversations, sending, actions, administration, the WebSocket,
//! and what happens when the server or the login goes wrong
//! (docs/spec.md "Monitor engine", "TeamTalk sessions", "state and events").

use conformance::device::register;
use conformance::monitor::{add, events, last_seq, summary, wait_event, wait_status};
use conformance::tt::{Account, Server};
use conformance::*;

#[test]
fn it_logs_in_and_sees_the_server() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let bob = tt.person("bob");
    let id = add(&d, &tt, "alice");
    let sum = summary(&d, id);
    assert_eq!(sum["server_name"], "Conformance");
    assert!(
        sum["reason"].is_null() || sum.get("reason").is_none(),
        "no reason while logged in"
    );
    assert!(sum["user_count"].as_i64().unwrap() >= 2);
    let view = d.get(&format!("/v1/servers/{id}"));
    let state = &view["state"];
    assert_eq!(state["info"]["name"], "Conformance");
    assert_eq!(state["info"]["motd"], "Hello");
    let me = state["me"]["user_id"].as_i64().unwrap();
    assert!(me > 0);
    let users = state["users"].as_array().unwrap();
    let mon = users.iter().find(|u| u["id"] == me).unwrap();
    assert_eq!(
        (mon["nickname"].as_str(), mon["username"].as_str()),
        (Some("alice (monitor)"), Some("alice"))
    );
    assert!(users.iter().any(|u| u["username"] == "bob"));
    let root = state["channels"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["parent_id"] == 0)
        .unwrap()
        .clone();
    assert_eq!(root["path"], "/");
    // Bob sees the monitor, with its client name.
    bob.wait_for("the monitor", |e| match e {
        tt::Event::UserLoggedIn(u) if u.username == "alice" => Some(()),
        _ => None,
    });
    // The login's own listing isn't news: no events for people already there.
    let evs = events(&d, id, 0);
    assert!(
        evs.iter().all(|e| e["event"]["type"] == "connection"
            || e["event"]["type"] == "my_channel"
            || e["event"]["type"] == "server_updated"),
        "{evs:#?}"
    );
    assert!(
        evs.iter()
            .any(|e| e["event"]["type"] == "connection" && e["event"]["status"] == "logged_in")
    );
}

#[test]
fn people_coming_and_going_are_events() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let id = add(&d, &tt, "alice");
    let since = last_seq(&d);
    let carol = tt.person("carol");
    let e = wait_event(&d, id, since, "logged_in", |e| e["user"]["username"] == "carol");
    assert_eq!(e["server_id"], id);
    assert!(e["seq"].as_i64().unwrap() > since && e["time"].as_i64().unwrap() > 0);
    let u = &e["event"]["user"];
    assert_eq!(
        (u["nickname"].as_str(), u["client_name"].as_str()),
        (Some("Carol"), Some("Conformance"))
    );
    carol.join("/");
    wait_event(&d, id, since, "joined", |e| {
        e["user"]["username"] == "carol" && e["channel_path"] == "/"
    });
    carol.leave();
    wait_event(&d, id, since, "logged_out", |e| e["user"]["username"] == "carol");
}

#[test]
fn private_messages_make_conversations() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let bob = tt.person("bob");
    let id = add(&d, &tt, "alice");
    let mon = until("the monitor", 10, || bob.user_id("alice"));
    bob.say_to(mon, "Are you there?");
    let c = until("the conversation", 15, || {
        d.get("/v1/conversations")["conversations"]
            .as_array()
            .and_then(|l| l.first().cloned())
    });
    assert_eq!(
        (c["username"].as_str(), c["nickname"].as_str()),
        (Some("bob"), Some("Bob"))
    );
    assert_eq!(
        (
            c["active"].as_bool(),
            c["unread"].as_i64(),
            c["last_text"].as_str(),
            c["last_outgoing"].as_bool()
        ),
        (Some(true), Some(1), Some("Are you there?"), Some(false))
    );
    assert_eq!(c["server_id"], id);
    let cid = c["id"].as_i64().unwrap();
    // Its unread count is in the summary.
    assert_eq!(summary(&d, id)["unread_private_messages"], 1);
    // The event says it too.
    let e = wait_event(&d, id, 0, "message", |e| e["message"]["kind"] == "user");
    let m = &e["event"]["message"];
    assert_eq!(
        (m["text"].as_str(), m["outgoing"].as_bool(), m["intercepted"].as_bool()),
        (Some("Are you there?"), Some(false), Some(false))
    );
    assert_eq!(m["from"]["username"], "bob");
    // A reply through the monitor reaches Bob, kept as outgoing.
    let bob_id = c["user_id"].as_i64().unwrap();
    d.post(
        &format!("/v1/servers/{id}/messages"),
        json!({ "to": "user", "user_id": bob_id, "conversation_id": cid, "text": "Yes  " }),
    )
    .expect(204);
    bob.wait_for("the reply", |e| match e {
        tt::Event::MessageReceived(m) if m.text == "Yes" => Some(()),
        _ => None,
    });
    let msgs = d.get(&format!("/v1/servers/{id}/conversations/{cid}/messages"));
    msgs.expect(200);
    assert!(msgs["seq"].is_i64());
    assert_eq!(msgs["conversation"]["id"], cid);
    let list: Vec<(bool, String, bool)> = msgs["messages"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| {
            (
                m["outgoing"].as_bool().unwrap(),
                m["text"].as_str().unwrap().into(),
                m["read"].as_bool().unwrap(),
            )
        })
        .collect();
    assert_eq!(
        list,
        [(false, "Are you there?".into(), false), (true, "Yes".into(), true)]
    );
    // Reading.
    d.post_empty(&format!("/v1/servers/{id}/conversations/{cid}/read"))
        .expect(204);
    assert_eq!(d.get("/v1/conversations")["conversations"][0]["unread"], 0);
    // Paging: before an id, newest `limit`, oldest first.
    for i in 0..5 {
        bob.say_to(mon, &format!("m{i}"));
    }
    until("all five", 15, || {
        (d.get(&format!("/v1/servers/{id}/conversations/{cid}/messages"))["messages"]
            .as_array()
            .unwrap()
            .len()
            == 7)
            .then_some(())
    });
    let page = d.get(&format!("/v1/servers/{id}/conversations/{cid}/messages?limit=2"));
    let texts: Vec<&str> = page["messages"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["text"].as_str().unwrap())
        .collect();
    assert_eq!(texts, ["m3", "m4"]);
    let first = page["messages"][0]["id"].as_i64().unwrap();
    let older = d.get(&format!(
        "/v1/servers/{id}/conversations/{cid}/messages?before={first}&limit=2"
    ));
    let texts: Vec<&str> = older["messages"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["text"].as_str().unwrap())
        .collect();
    assert_eq!(texts, ["m1", "m2"]);
    // Bob leaves: the conversation ends, and replies are refused.
    bob.leave();
    until("the conversation ending", 15, || {
        (d.get("/v1/conversations")["conversations"][0]["active"] == false).then_some(())
    });
    d.post(
        &format!("/v1/servers/{id}/messages"),
        json!({ "to": "user", "user_id": bob_id, "conversation_id": cid, "text": "hello?" }),
    )
    .expect_error(409, "That person has logged out, so this conversation has ended");
    // Deleting it.
    d.delete(&format!("/v1/servers/{id}/conversations/{cid}")).expect(204);
    assert_eq!(d.get("/v1/conversations")["conversations"], json!([]));
    d.get(&format!("/v1/servers/{id}/conversations/{cid}/messages"))
        .expect_error(404, "No such conversation");
}

#[test]
fn a_conversation_follows_the_person_not_the_user_id() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let bob = tt.person("bob");
    let id = add(&d, &tt, "alice");
    let mon = until("the monitor", 10, || bob.user_id("alice"));
    bob.say_to(mon, "first");
    let c1 = until("a conversation", 15, || {
        d.get("/v1/conversations")["conversations"]
            .as_array()
            .and_then(|l| l.first().cloned())
    });
    bob.leave();
    until("it ending", 15, || {
        (d.get("/v1/conversations")["conversations"][0]["active"] == false).then_some(())
    });
    let bob2 = tt.person("bob");
    let mon2 = until("the monitor", 10, || bob2.user_id("alice"));
    bob2.say_to(mon2, "second");
    let list = until("a second conversation", 15, || {
        let l = d.get("/v1/conversations")["conversations"]
            .as_array()
            .cloned()
            .unwrap_or_default();
        (l.len() == 2).then_some(l)
    });
    assert_eq!(list[0]["last_text"], "second", "newest first");
    assert_ne!(list[0]["id"], c1["id"]);
    assert_eq!(list[0]["active"], true);
    // Sending with the old conversation is refused even though Bob is back.
    d.post(
        &format!("/v1/servers/{id}/messages"),
        json!({ "to": "user", "user_id": list[0]["user_id"], "conversation_id": c1["id"], "text": "x" }),
    )
    .expect_error(409, "That person has logged out, so this conversation has ended");
}

#[test]
fn sending_checks_who_and_where() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let bob = tt.person("bob");
    bob.join("/");
    let id = add(&d, &tt, "alice");
    let me = d.get(&format!("/v1/servers/{id}"))["state"]["me"]["user_id"]
        .as_i64()
        .unwrap();
    let send = |body: Value| d.post(&format!("/v1/servers/{id}/messages"), body);
    send(json!({ "to": "user", "user_id": 99999, "text": "x" }))
        .expect_error(409, "That person has logged out, so this conversation has ended");
    send(json!({ "to": "user", "user_id": me, "text": "x" }))
        .expect_error(409, "That person has logged out, so this conversation has ended");
    // Not in a channel yet.
    send(json!({ "to": "channel", "text": "x" })).expect_error(409, "The monitor is not in a channel; join one first");
    send(json!({ "to": "channel", "channel_id": 99999, "text": "x" })).expect_error(404, "No such channel");
    // Joined: to its own channel.
    d.post(
        &format!("/v1/servers/{id}/actions"),
        json!({ "action": "join", "channel": "/" }),
    )
    .expect(204);
    until("in the channel", 10, || {
        d.get(&format!("/v1/servers/{id}"))["state"]["me"]["channel_id"].as_i64()
    });
    send(json!({ "to": "channel", "text": "Hello channel" })).expect(204);
    bob.wait_for("the channel message", |e| match e {
        tt::Event::MessageReceived(m) if m.text == "Hello channel" => Some(()),
        _ => None,
    });
    // Channel messages come back from the server as events.
    wait_event(&d, id, 0, "message", |e| {
        e["message"]["kind"] == "channel" && e["message"]["outgoing"] == true
    });
    // Long messages are sent in parts and arrive whole.
    let long: String = (0..1200).map(|i| char::from(b'a' + (i % 26) as u8)).collect();
    let bob_id = bob.user_id("bob").unwrap() as i64;
    send(json!({ "to": "user", "user_id": bob_id, "text": long })).expect(204);
    bob.wait_for("the long one", |e| match e {
        tt::Event::MessageReceived(m) if m.text == long => Some(()),
        _ => None,
    });
}

#[test]
fn messages_from_bob_in_the_monitors_channel() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let bob = tt.person("bob");
    bob.join("/");
    let id = add(&d, &tt, "alice");
    d.post(
        &format!("/v1/servers/{id}/actions"),
        json!({ "action": "join", "channel": "/" }),
    )
    .expect(204);
    until("in the channel", 10, || {
        d.get(&format!("/v1/servers/{id}"))["state"]["me"]["channel_id"].as_i64()
    });
    let since = last_seq(&d);
    bob.say_in_channel("hi all");
    let e = wait_event(&d, id, since, "message", |e| e["message"]["kind"] == "channel");
    let m = &e["event"]["message"];
    assert_eq!(
        (
            m["text"].as_str(),
            m["channel_path"].as_str(),
            m["intercepted"].as_bool()
        ),
        (Some("hi all"), Some("/"), Some(false))
    );
    // Channel messages aren't conversations.
    assert_eq!(d.get("/v1/conversations")["conversations"], json!([]));
}

#[test]
fn actions() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let bob = tt.person("bob");
    let id = add(&d, &tt, "admin");
    let act = |a: Value| d.post(&format!("/v1/servers/{id}/actions"), a);
    act(json!({ "action": "join", "channel": "/Nowhere/" })).expect_error(404, "There is no channel /Nowhere/");
    act(json!({ "action": "join", "channel": "/" })).expect(204);
    let root = until("in the root", 10, || {
        d.get(&format!("/v1/servers/{id}"))["state"]["me"]["channel_id"].as_i64()
    });
    act(json!({ "action": "leave" })).expect(204);
    until("out of it", 10, || {
        d.get(&format!("/v1/servers/{id}"))["state"]["me"]["channel_id"]
            .is_null()
            .then_some(())
    });
    act(json!({ "action": "join", "channel_id": root })).expect(204);
    // Nickname: Bob sees it, and it's kept in the settings.
    act(json!({ "action": "nickname", "nickname": "  Watcher  " })).expect(204);
    bob.wait_for("the new nickname", |e| match e {
        tt::Event::UserUpdated(u) if u.nickname == "Watcher" => Some(()),
        _ => None,
    });
    assert_eq!(d.get(&format!("/v1/servers/{id}/config"))["nickname"], "Watcher");
    // Status: the gender stays unless given.
    // (Only presence fields change, so the login stays.)
    let mut input = tt.monitor_input("admin");
    input["nickname"] = json!("Watcher");
    input["status_mode"] = json!(256);
    d.put(&format!("/v1/servers/{id}"), input).expect(204);
    act(json!({ "action": "status", "status_mode": 2, "status_msg": "Away" })).expect(204);
    let cfg = d.get(&format!("/v1/servers/{id}/config"));
    assert_eq!(
        (cfg["status_mode"].as_i64(), cfg["status_msg"].as_str()),
        (Some(256), Some("Away"))
    );
    // Moving, kicking and banning Bob (as an admin).
    let bob_id = until("Bob's id", 10, || {
        d.get(&format!("/v1/servers/{id}"))["state"]["users"]
            .as_array()
            .unwrap()
            .iter()
            .find(|u| u["username"] == "bob")
            .and_then(|u| u["id"].as_i64())
    });
    act(json!({ "action": "move", "user_id": bob_id, "channel_id": root })).expect(204);
    bob.wait_for("being moved", |e| {
        matches!(e, tt::Event::UserJoined { .. }).then_some(())
    });
    act(json!({ "action": "kick", "user_id": bob_id, "channel_id": root })).expect(204);
    act(json!({ "action": "kick", "user_id": bob_id })).expect(204);
    bob.wait_for("being kicked", |e| matches!(e, tt::Event::Kicked { .. }).then_some(()));
}

#[test]
fn the_server_refusing_a_command_is_a_422() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let _bob = tt.person("bob");
    let id = add(&d, &tt, "alice");
    let bob_id = until("Bob", 10, || {
        d.get(&format!("/v1/servers/{id}"))["state"]["users"]
            .as_array()
            .unwrap()
            .iter()
            .find(|u| u["username"] == "bob")
            .and_then(|u| u["id"].as_i64())
    });
    let r = d.post(
        &format!("/v1/servers/{id}/actions"),
        json!({ "action": "kick", "user_id": bob_id }),
    );
    assert_eq!(r.status, 422, "{r:?}");
    assert!(!r.error().is_empty(), "the server's own words");
    let r = d.post(&format!("/v1/servers/{id}/admin"), json!({ "command": "listaccounts" }));
    assert_eq!(r.status, 422, "{r:?}");
}

#[test]
fn administration_through_the_monitor() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let id = add(&d, &tt, "admin");
    let admin = |command: &str, params: Value| {
        d.post(
            &format!("/v1/servers/{id}/admin"),
            json!({ "command": command, "params": params }),
        )
    };
    let list = admin("listaccounts", json!({}));
    list.expect(200);
    let names: Vec<&str> = list["lines"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|l| l["username"].as_str())
        .collect();
    for n in ["admin", "alice", "bob", "carol"] {
        assert!(names.contains(&n), "{n} in {names:?}");
    }
    assert!(
        list["lines"].as_array().unwrap().iter().all(|l| l["type"] != "ok"),
        "the ok line is left out"
    );
    admin(
        "newaccount",
        json!({ "username": "dave", "password": "dave-pw", "usertype": 1, "userrights": 259591 }),
    )
    .expect(200);
    let after = admin("listaccounts", json!({}));
    assert!(
        after["lines"]
            .as_array()
            .unwrap()
            .iter()
            .any(|l| l["username"] == "dave")
    );
    admin("delaccount", json!({ "username": "dave" })).expect(200);
    // Ban by the old app's `bantype`, then listed.
    admin("ban", json!({ "username": "carol", "bantype": 2 })).expect(200);
    let bans = admin("listbans", json!({}));
    assert!(
        bans["lines"]
            .as_array()
            .unwrap()
            .iter()
            .any(|l| l["username"] == "carol"),
        "{:?}",
        bans.json
    );
    admin("unban", json!({ "username": "carol", "type": 2 })).expect(200);
    let stats = admin("querystats", json!({}));
    stats.expect(200);
    assert!(!stats["lines"].as_array().unwrap().is_empty());
    admin("updateserver", json!({ "motdraw": "New MOTD" })).expect(200);
    until("the new MOTD", 10, || {
        (d.get(&format!("/v1/servers/{id}"))["state"]["info"]["motd"] == "New MOTD").then_some(())
    });
}

#[test]
fn the_configured_channel_is_joined_with_its_password_after_login() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let admin = tt.person("admin");
    // A channel with a password, made by the admin.
    let root = admin.snapshot().channels.iter().find(|c| c.parent_id == 0).unwrap().id;
    admin
        .client
        .make_channel(&ttng_core::ChannelSpec {
            parent_id: root,
            name: "Locked".into(),
            permanent: true,
            password: Some("sesame".into()),
            ..Default::default()
        })
        .unwrap();
    let mut input = tt.monitor_input("alice");
    input["channel"] = json!("locked");
    input["channel_password"] = json!("sesame");
    let id = d.post("/v1/servers", input)["id"].as_i64().unwrap();
    wait_status(&d, id, "logged_in", 20);
    let ch = until("in Locked", 10, || {
        d.get(&format!("/v1/servers/{id}"))["state"]["me"]["channel_id"].as_i64()
    });
    let path = d.get(&format!("/v1/servers/{id}"))["state"]["channels"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["id"] == ch)
        .unwrap()["path"]
        .clone();
    assert_eq!(path, "/Locked/", "found without case, without slashes");
}

#[test]
fn a_refused_login_waits_and_says_why() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let mut input = tt.monitor_input("alice");
    input["password"] = json!("wrong");
    let id = d.post("/v1/servers", input)["id"].as_i64().unwrap();
    let sum = wait_status(&d, id, "login_failed", 20);
    assert!(
        sum["reason"].as_str().is_some_and(|r| !r.is_empty()),
        "the server's reason: {sum}"
    );
    // Fixing the password logs in at once (a new session).
    d.put(&format!("/v1/servers/{id}"), tt.monitor_input("alice"))
        .expect(204);
    wait_status(&d, id, "logged_in", 20);
}

#[test]
fn a_server_going_away_and_coming_back() {
    let mut tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let id = add(&d, &tt, "alice");
    tt.stop();
    let sum = wait_status(&d, id, "disconnected", 30);
    assert!(sum["reason"].is_string());
    assert_eq!(sum["user_count"], 0, "what it saw is forgotten");
    tt.restart();
    wait_status(&d, id, "logged_in", 30);
}

/// A fake server on a free port that writes `greeting` to every
/// connection and keeps it open (`hold`) or closes it.
fn fake_server(greeting: &'static [u8], hold: bool) -> u16 {
    let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = l.local_addr().unwrap().port();
    std::thread::spawn(move || {
        let mut kept = Vec::new();
        for c in l.incoming().flatten() {
            use std::io::Write;
            let mut c = c;
            let _ = c.write_all(greeting);
            if hold {
                kept.push(c);
            }
        }
    });
    port
}

#[test]
fn not_a_teamtalk_server() {
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let reason = |port: u16, status: &str, secs: u64| -> String {
        let id = d.post(
            "/v1/servers",
            json!({ "name": "fake", "host": "127.0.0.1", "tcp_port": port }),
        )["id"]
            .as_i64()
            .unwrap();
        let r = wait_status(&d, id, status, secs)["reason"]
            .as_str()
            .unwrap_or("")
            .to_owned();
        d.delete(&format!("/v1/servers/{id}")).expect(204);
        r
    };
    // A readable line that isn't a greeting.
    assert_eq!(
        reason(fake_server(b"hello world=1\r\n", true), "disconnected", 20),
        "Not a TeamTalk server (it said \"hello\")"
    );
    // Unreadable lines are skipped: a web server just closes.
    assert_eq!(
        reason(
            fake_server(b"HTTP/1.1 400 Bad Request\r\n\r\n", false),
            "disconnected",
            20
        ),
        "The server closed the connection"
    );
    // Nothing at all for 15 seconds.
    assert_eq!(
        reason(fake_server(b"", true), "disconnected", 30),
        "The server did not greet the monitor"
    );
    // Nobody listening.
    let free = conformance::free_port();
    let r = reason(free, "disconnected", 20);
    assert!(r.starts_with(&format!("Could not connect to 127.0.0.1:{free}")), "{r}");
}

#[test]
fn a_one_login_account_steps_aside_for_its_owner() {
    let tt = Server::start(&[Account::single("solo")]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let id = add(&d, &tt, "solo");
    let _me = tt.person("solo");
    let sum = wait_status(&d, id, "stepped_aside", 20);
    assert_eq!(
        sum["reason"],
        "Someone logged in with the same account, so the monitor stepped aside. It tries again in 2 minutes."
    );
}

#[test]
fn nickname_and_status_change_without_logging_in_again() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let bob = tt.person("bob");
    let id = add(&d, &tt, "alice");
    let mut input = tt.monitor_input("alice");
    input["nickname"] = json!("Renamed monitor");
    input["status_msg"] = json!("Watching");
    d.put(&format!("/v1/servers/{id}"), input).expect(204);
    bob.wait_for("the rename", |e| match e {
        tt::Event::UserUpdated(u) if u.nickname == "Renamed monitor" => Some(()),
        _ => None,
    });
    std::thread::sleep(std::time::Duration::from_secs(2));
    let relogged = bob
        .seen
        .lock()
        .unwrap()
        .iter()
        .filter(|e| matches!(e, tt::Event::UserLoggedOut(u) if u.username == "alice"))
        .count();
    assert_eq!(relogged, 0, "no logout for a presence change");
}

#[test]
fn disabling_pausing_and_removing_end_the_login() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let bob = tt.person("bob");
    let id = add(&d, &tt, "alice");
    let gone = |what: &str| {
        bob.wait_for(what, |e| {
            matches!(e, tt::Event::UserLoggedOut(u) if u.username == "alice").then_some(())
        });
    };
    let mut off = tt.monitor_input("alice");
    off["enabled"] = json!(false);
    d.put(&format!("/v1/servers/{id}"), off).expect(204);
    gone("the monitor leaving when disabled");
    d.put(&format!("/v1/servers/{id}"), tt.monitor_input("alice"))
        .expect(204);
    wait_status(&d, id, "logged_in", 20);
    // The old app's pause.
    d.post(&format!("/v1/servers/{id}/pause"), json!({ "minutes": 5 }))
        .expect(204);
    gone("the monitor leaving when paused");
    wait_status(&d, id, "paused", 10);
    d.delete(&format!("/v1/servers/{id}/pause")).expect(204);
    wait_status(&d, id, "logged_in", 20);
    // A pause that runs out.
    d.post(&format!("/v1/servers/{id}/pause"), json!({ "minutes": 1 }))
        .expect(204);
    wait_status(&d, id, "paused", 10);
    d.delete(&format!("/v1/servers/{id}")).expect(204);
    gone("the monitor leaving when removed");
}

#[test]
fn quiet_keeps_the_login_and_steps_aside_for_a_one_login_owner() {
    let tt = Server::start(&[Account::single("solo")]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let id = add(&d, &tt, "solo");
    d.post(
        &format!("/v1/servers/{id}/pause"),
        json!({ "install_id": "phone", "seconds": 60 }),
    )
    .expect(204);
    std::thread::sleep(std::time::Duration::from_secs(2));
    assert_eq!(summary(&d, id)["status"], "logged_in", "only quiet: still logged in");
    let me = tt.person("solo");
    let sum = wait_status(&d, id, "stepped_aside", 20);
    assert_eq!(
        sum["reason"],
        "You're connected to this server with the same account, so the monitor stepped aside. It logs in again when you disconnect."
    );
    std::thread::sleep(std::time::Duration::from_secs(5));
    assert_eq!(
        summary(&d, id)["status"],
        "stepped_aside",
        "it waits instead of logging in over the owner"
    );
    me.leave();
    d.delete(&format!("/v1/servers/{id}/pause?install_id=phone"))
        .expect(204);
    wait_status(&d, id, "logged_in", 20);
}

#[test]
fn a_dormant_sign_ups_servers_arent_monitored_until_it_returns() {
    let tt = Server::start(&[]);
    let mut s = Service::start();
    let (d, r) = register(&s, "x");
    let bob = tt.person("bob");
    let id = add(&d, &tt, "alice");
    s.db()
        .execute(
            "UPDATE devices SET last_seen = ?1 WHERE id = ?2",
            rusqlite::params![now_ms() - 15 * DAY, r["device_id"].as_i64().unwrap()],
        )
        .unwrap();
    s.restart();
    std::thread::sleep(std::time::Duration::from_secs(3));
    let logged_in = bob.snapshot().users.iter().any(|u| u.username == "alice");
    assert!(!logged_in, "not monitored while dormant");
    d.get("/v1/me").expect(200);
    wait_status(&d, id, "logged_in", 20);
}

#[test]
fn the_websocket() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let (other, _) = register(&s, "other");
    let id = add(&d, &tt, "alice");
    let other_id = add(&other, &tt, "bob");
    // Refused without a token.
    assert_eq!(s.client().websocket_refused(""), 401);
    let mut ws = d.websocket("");
    let ready = ws.until(5, "ready", |m| m["type"] == "ready");
    assert!(ready["seq"].is_i64());
    // Pings are answered.
    ws.send_text("{\"type\":\"ping\"}");
    let pong = ws.until(5, "pong", |m| m["type"] == "pong");
    assert!(pong["seq"].is_i64());
    // Live events of its own servers only.
    let carol = tt.person("carol");
    let ev = ws.until(15, "Carol's login", |m| {
        m["type"] == "event"
            && m["event"]["event"]["type"] == "logged_in"
            && m["event"]["event"]["user"]["username"] == "carol"
    });
    assert_eq!(ev["event"]["server_id"], id);
    let foreign = ws.next(3);
    assert!(
        foreign.is_none_or(|m| m["event"]["server_id"] != other_id),
        "nothing from another sign-up's server"
    );
    drop(carol);
    // Catching up from a number: missed events first, then ready.
    let seq = ev["event"]["seq"].as_i64().unwrap();
    let mut late = d.websocket(&format!("?since={}", seq - 1));
    let first = late.until(5, "the missed event", |m| m["type"] == "event");
    assert_eq!(first["event"]["seq"], seq);
    late.until(5, "ready after", |m| m["type"] == "ready");
    // A number past the end: the log was started over.
    let mut ahead = d.websocket("?since=99999999");
    let r = ahead.until(5, "reset", |m| m["type"] == "reset");
    assert!(r["seq"].is_i64());
    ahead.until(5, "ready", |m| m["type"] == "ready");
}

#[test]
fn events_since_limit_and_gaps() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let id = add(&d, &tt, "alice");
    let since = last_seq(&d);
    for name in ["bob", "carol"] {
        let p = tt.person(name);
        p.leave();
    }
    until("four events", 15, || (events(&d, id, since).len() >= 4).then_some(()));
    let two = d.get(&format!("/v1/events?since={since}&limit=2"));
    assert_eq!(two["events"].as_array().unwrap().len(), 2);
    let seqs: Vec<i64> = two["events"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| e["seq"].as_i64().unwrap())
        .collect();
    assert!(seqs[0] < seqs[1], "oldest first");
    let recent = d.get("/v1/events?limit=2");
    let rseqs: Vec<i64> = recent["events"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| e["seq"].as_i64().unwrap())
        .collect();
    assert_eq!(rseqs.len(), 2);
    assert_eq!(
        *rseqs.last().unwrap(),
        recent["last_seq"].as_i64().unwrap(),
        "the newest, oldest first"
    );
    // Asking from before the oldest kept: a gap.
    s.db()
        .execute("DELETE FROM events WHERE seq <= ?1", [since + 1])
        .unwrap();
    let gap = d.get("/v1/events?since=1");
    assert_eq!(gap["gap"], true);
    assert_eq!(d.get("/v1/events?since=0")["gap"], false, "0 means from the start");
    // Limits are clamped (1 to 1000).
    assert_eq!(
        d.get("/v1/events?since=0&limit=0")["events"].as_array().unwrap().len(),
        1
    );
}

#[test]
fn removing_a_server_removes_its_events_and_conversations() {
    let tt = Server::start(&[]);
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let bob = tt.person("bob");
    let id = add(&d, &tt, "alice");
    let mon = until("the monitor", 10, || bob.user_id("alice"));
    bob.say_to(mon, "hi");
    until("the conversation", 15, || {
        d.get("/v1/conversations")["conversations"]
            .as_array()
            .and_then(|l| l.first().cloned())
    });
    d.delete(&format!("/v1/servers/{id}")).expect(204);
    let count = |t: &str| -> i64 {
        s.db()
            .query_row(&format!("SELECT COUNT(*) FROM {t} WHERE server_id = ?1"), [id], |r| {
                r.get(0)
            })
            .unwrap()
    };
    assert_eq!((count("events"), count("conversations"), count("messages")), (0, 0, 0));
}
