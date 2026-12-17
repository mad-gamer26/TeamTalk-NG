//! Push notifications as they reach Apple and Google (fake endpoints):
//! payloads, sealing, headers, every preference, quiet installs, Android,
//! phones that are gone, sync notices, phone checks and outage notices
//! (docs/spec.md "Push notifications").

use conformance::device::register;
use conformance::fakes::{Got, PushFakes, open_sealed};
use conformance::monitor::{add, wait_status};
use conformance::tt::Server;
use conformance::*;

struct World {
    tt: Server,
    s: Service,
    push: PushFakes,
    d: Client,
    key: String,
    id: i64,
}

const TOKEN: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

fn world_with(encrypt: bool, user: &str) -> World {
    let tt = Server::start(&[]);
    let push = PushFakes::start();
    let s = Service::with(Options {
        push: Some(push.clone()),
        encrypt,
        ..Default::default()
    });
    let (d, r) = register(&s, "Phone");
    d.put(
        "/v1/me/push",
        json!({ "apns_token": TOKEN, "install_id": "phone-1", "app_ref": "ref-1" }),
    )
    .expect(204);
    let id = add(&d, &tt, user);
    push.apns.clear();
    World {
        tt,
        s,
        push,
        d,
        key: r["push_key"].as_str().unwrap().to_owned(),
        id,
    }
}

fn world() -> World {
    world_with(true, "alice")
}

/// The alert pushes (not background checks) Apple got so far.
fn alerts(w: &World) -> Vec<Got> {
    w.push
        .apple()
        .into_iter()
        .filter(|g| g.header("apns-push-type") == Some("alert"))
        .collect()
}

/// Waits for an alert whose opened content `ok` accepts; (request, content).
#[track_caller]
fn wait_alert(w: &World, what: &str, ok: impl Fn(&Value) -> bool) -> (Got, Value) {
    until(what, 20, || {
        alerts(w).into_iter().find_map(|g| {
            let content = content(w, &g);
            ok(&content).then_some((g, content))
        })
    })
}

fn content(w: &World, g: &Got) -> Value {
    let ttng = &g.body["ttng"];
    if let Some(sealed) = ttng["sealed"].as_str() {
        open_sealed(&w.key, sealed)
    } else {
        ttng["content"].clone()
    }
}

fn bob_says_privately(w: &World, text: &str) -> conformance::tt::Person {
    let bob = w.tt.person("bob");
    let mon = until("the monitor", 10, || bob.user_id("alice"));
    bob.say_to(mon, text);
    bob
}

fn set_prefs(w: &World, prefs: Value) {
    w.d.put("/v1/me/prefs", prefs).expect(200);
}

#[test]
fn a_private_message_reaches_the_phone_sealed() {
    let w = world();
    set_prefs(&w, json!({ "logins": "none" }));
    let _bob = bob_says_privately(&w, "Hello there");
    let (g, c) = wait_alert(&w, "the private message", |c| c["category"] == "TTNG_PRIVATE_MESSAGE");
    assert_eq!(g.method, "POST");
    assert_eq!(g.path, format!("/3/device/{TOKEN}"));
    assert_eq!(g.header("apns-topic"), Some("com.example.app"));
    assert_eq!(g.header("apns-priority"), Some("10"));
    let auth = g.header("authorization").unwrap();
    assert!(auth.starts_with("bearer ") || auth.starts_with("Bearer "), "{auth}");
    // The token: ES256, its key id, the team as issuer.
    use base64::Engine;
    let parts: Vec<&str> = auth[7..].split('.').collect();
    let head: Value = serde_json::from_slice(
        &base64::engine::general_purpose::URL_SAFE_NO_PAD
            .decode(parts[0])
            .unwrap(),
    )
    .unwrap();
    let claims: Value = serde_json::from_slice(
        &base64::engine::general_purpose::URL_SAFE_NO_PAD
            .decode(parts[1])
            .unwrap(),
    )
    .unwrap();
    assert_eq!(
        (head["alg"].as_str(), head["kid"].as_str()),
        (Some("ES256"), Some("KEYID12345"))
    );
    assert_eq!(claims["iss"], "TEAMID1234");
    // Apple sees only a placeholder.
    let aps = &g.body["aps"];
    assert_eq!(
        aps["alert"],
        json!({ "title": "TeamTalk NG", "body": "New activity on a monitored server" })
    );
    assert_eq!(aps["mutable-content"], 1);
    assert_eq!(aps["category"], "TTNG_PRIVATE_MESSAGE");
    assert_eq!(aps["sound"], "user_msg.wav");
    assert!(
        aps["thread-id"]
            .as_str()
            .unwrap()
            .starts_with(&format!("server-{}-pm-", w.id))
    );
    assert_eq!(
        (g.body["ttng"]["v"].as_i64(), g.body["ttng"]["ref"].as_str()),
        (Some(1), Some("ref-1"))
    );
    assert!(
        !g.raw.contains("Hello there") && !g.raw.contains("Bob"),
        "nothing readable: {}",
        g.raw
    );
    // The phone opens the real words.
    assert_eq!(c["title"], "Test server");
    assert_eq!(c["subtitle"], "");
    assert_eq!(c["body"], "Private message from Bob: Hello there");
    assert_eq!(c["sound"], "user_msg.wav");
    let data = &c["data"];
    assert_eq!(
        (
            data["server_id"].as_i64(),
            data["event"].as_str(),
            data["username"].as_str(),
            data["nickname"].as_str()
        ),
        (Some(w.id), Some("private_message"), Some("bob"), Some("Bob"))
    );
    assert!(data["user_id"].is_i64() && data["conversation_id"].is_i64(), "{data}");
    // One push for one message.
    std::thread::sleep(std::time::Duration::from_secs(2));
    assert_eq!(alerts(&w).len(), 1);
}

#[test]
fn unsealed_when_encryption_is_off() {
    let w = world_with(false, "alice");
    let _bob = bob_says_privately(&w, "Plain");
    let (g, c) = wait_alert(&w, "the message", |c| c["category"] == "TTNG_PRIVATE_MESSAGE");
    assert_eq!(
        g.body["aps"]["alert"],
        json!({ "title": "Test server", "body": "Private message from Bob: Plain" })
    );
    assert!(g.body["ttng"].get("sealed").is_none());
    assert_eq!(c["body"], "Private message from Bob: Plain");
}

#[test]
fn logins_and_logouts_follow_the_preferences() {
    let w = world();
    let carol = w.tt.person("carol");
    let (g, c) = wait_alert(&w, "Carol's login", |c| c["body"] == "Carol logged in");
    assert_eq!(
        (c["category"].as_str(), c["sound"].as_str(), c["title"].as_str()),
        (Some("TTNG_PRESENCE"), Some("logged_on.wav"), Some("Test server"))
    );
    assert_eq!(c["data"]["event"], "logged_in");
    assert_eq!(g.body["aps"]["thread-id"], format!("server-{}", w.id));
    carol.leave();
    let (_, c) = wait_alert(&w, "Carol's logout", |c| c["body"] == "Carol logged out");
    assert_eq!(
        (c["sound"].as_str(), c["data"]["event"].as_str()),
        (Some("logged_off.wav"), Some("logged_out"))
    );
    // Watched only: only people listed (username without case, or nickname).
    set_prefs(
        &w,
        json!({ "logins": "watched", "logouts": "none", "watched": ["  BOB "] }),
    );
    w.push.apns.clear();
    let carol = w.tt.person("carol");
    let bob = w.tt.person("bob");
    wait_alert(&w, "Bob's login", |c| c["body"] == "Bob logged in");
    carol.leave();
    bob.leave();
    std::thread::sleep(std::time::Duration::from_secs(3));
    let bodies: Vec<String> = alerts(&w)
        .iter()
        .map(|g| content(&w, g)["body"].as_str().unwrap().to_owned())
        .collect();
    assert_eq!(bodies, ["Bob logged in"], "Carol not watched; logouts off");
    // Ignored people are never news, even when watched.
    set_prefs(&w, json!({ "logins": "all", "ignored": ["bob"] }));
    w.push.apns.clear();
    let _bob = w.tt.person("bob");
    std::thread::sleep(std::time::Duration::from_secs(3));
    assert!(alerts(&w).is_empty());
}

#[test]
fn private_messages_can_be_turned_off_and_people_ignored() {
    let w = world();
    set_prefs(&w, json!({ "private_messages": false, "logins": "none" }));
    let _bob = bob_says_privately(&w, "silent");
    std::thread::sleep(std::time::Duration::from_secs(3));
    assert!(alerts(&w).is_empty());
    set_prefs(&w, json!({ "ignored": ["Bob"], "logins": "none" }));
    let _bob2 = bob_says_privately(&w, "still silent");
    std::thread::sleep(std::time::Duration::from_secs(3));
    assert!(alerts(&w).is_empty(), "ignored by nickname");
}

#[test]
fn muting_everything_or_one_server() {
    let w = world();
    set_prefs(&w, json!({ "muted_until": now_ms() + HOUR }));
    let _bob = bob_says_privately(&w, "muted");
    std::thread::sleep(std::time::Duration::from_secs(3));
    assert!(alerts(&w).is_empty(), "muted until later");
    set_prefs(&w, json!({ "muted_until": now_ms() - 1 }));
    let _bob2 = bob_says_privately(&w, "past");
    wait_alert(&w, "after the mute ended", |c| {
        c["body"] == "Private message from Bob: past"
    });
    set_prefs(&w, json!({ "muted_servers": [w.id] }));
    w.push.apns.clear();
    let _bob3 = bob_says_privately(&w, "muted server");
    std::thread::sleep(std::time::Duration::from_secs(3));
    assert!(alerts(&w).is_empty());
}

#[test]
fn channel_messages_by_mention_all_or_none() {
    let w = world();
    w.d.post(
        &format!("/v1/servers/{}/actions", w.id),
        json!({ "action": "join", "channel": "/" }),
    )
    .expect(204);
    let bob = w.tt.person("bob");
    bob.join("/");
    set_prefs(&w, json!({ "logins": "none", "mention_words": ["pizza"] }));
    std::thread::sleep(std::time::Duration::from_secs(1));
    w.push.apns.clear();
    bob.say_in_channel("nothing for you");
    bob.say_in_channel("hey ALICE (MONITOR), you there");
    bob.say_in_channel("who wants PIZZA");
    let (g, c) = wait_alert(&w, "the mention", |c| {
        c["body"] == "Channel message from Bob: hey ALICE (MONITOR), you there"
    });
    assert_eq!(
        (c["category"].as_str(), c["sound"].as_str(), c["data"]["event"].as_str()),
        (
            Some("TTNG_CHANNEL_MESSAGE"),
            Some("channel_msg.wav"),
            Some("channel_message")
        )
    );
    assert_eq!(g.body["aps"]["thread-id"], format!("server-{}-channel", w.id));
    wait_alert(&w, "the mention word", |c| {
        c["body"] == "Channel message from Bob: who wants PIZZA"
    });
    std::thread::sleep(std::time::Duration::from_secs(2));
    assert_eq!(alerts(&w).len(), 2, "not the one without a mention");
    set_prefs(&w, json!({ "logins": "none", "channel_messages": "all" }));
    bob.say_in_channel("anything");
    wait_alert(&w, "all", |c| c["body"] == "Channel message from Bob: anything");
    set_prefs(&w, json!({ "logins": "none", "channel_messages": "none" }));
    w.push.apns.clear();
    bob.say_in_channel("hey alice (monitor)");
    std::thread::sleep(std::time::Duration::from_secs(3));
    assert!(alerts(&w).is_empty());
}

#[test]
fn broadcasts() {
    let w = world();
    set_prefs(&w, json!({ "logins": "none" }));
    let admin = w.tt.person("admin");
    admin
        .client
        .send_message(conformance::tt::MessageTarget::Broadcast, "Going down soon")
        .unwrap();
    let (_, c) = wait_alert(&w, "the broadcast", |c| c["category"] == "TTNG_BROADCAST");
    assert_eq!(
        (c["body"].as_str(), c["sound"].as_str(), c["data"]["event"].as_str()),
        (
            Some("Broadcast message from Admin: Going down soon"),
            Some("broadcast_msg.wav"),
            Some("broadcast")
        )
    );
    set_prefs(&w, json!({ "logins": "none", "broadcasts": false }));
    w.push.apns.clear();
    admin
        .client
        .send_message(conformance::tt::MessageTarget::Broadcast, "again")
        .unwrap();
    std::thread::sleep(std::time::Duration::from_secs(3));
    assert!(alerts(&w).is_empty());
}

#[test]
fn long_texts_are_cut() {
    let w = world();
    let long = "x".repeat(1500);
    let _bob = bob_says_privately(&w, &long);
    let (_, c) = wait_alert(&w, "the long one", |c| c["category"] == "TTNG_PRIVATE_MESSAGE");
    assert_eq!(c["body"], format!("Private message from Bob: {}…", "x".repeat(1200)));
}

#[test]
fn being_kicked_and_the_same_account_logging_in() {
    let w = world_with(true, "carol");
    set_prefs(&w, json!({ "logins": "none" }));
    let admin = w.tt.person("admin");
    let mon = until("the monitor", 10, || admin.user_id("carol"));
    admin.client.kick_user(mon, false).unwrap();
    let (_, c) = wait_alert(&w, "the kick", |c| c["data"]["event"] == "kicked");
    assert_eq!(
        (c["body"].as_str(), c["sound"].as_str(), c["category"].as_str()),
        (
            Some("Server connectivity: Admin kicked the monitor from the server"),
            Some("serverlost.wav"),
            Some("TTNG_CONNECTION")
        )
    );
    std::thread::sleep(std::time::Duration::from_secs(3));
    if !old_bug("a kick also pushes \"lost the server\"") {
        assert_eq!(alerts(&w).len(), 1, "only the kick, not \"lost the server\" too");
    }
    set_prefs(&w, json!({ "logins": "none", "connection": false }));
    wait_status(&w.d, w.id, "logged_in", 30);
    w.push.apns.clear();
    let mon = until("the monitor back", 10, || admin.user_id("carol"));
    admin.client.kick_user(mon, false).unwrap();
    std::thread::sleep(std::time::Duration::from_secs(3));
    assert!(alerts(&w).is_empty(), "connection notices off");
}

#[test]
fn a_quiet_install_isnt_told_but_the_accounts_others_are() {
    let w = world();
    w.d.put(
        "/v1/me/push",
        json!({ "apns_token": "bb".repeat(32), "install_id": "phone-2", "app_ref": "ref-2" }),
    )
    .expect(204);
    w.d.post(
        &format!("/v1/servers/{}/pause", w.id),
        json!({ "install_id": "phone-1", "seconds": 120 }),
    )
    .expect(204);
    let only_other = [format!("/3/device/{}", "bb".repeat(32))];
    if testing_old() {
        set_prefs(&w, json!({ "logins": "none" }));
        let _bob = bob_says_privately(&w, "to the other phone");
        wait_alert(&w, "the message", |c| {
            c["body"] == "Private message from Bob: to the other phone"
        });
        std::thread::sleep(std::time::Duration::from_secs(2));
        let to: Vec<String> = alerts(&w).iter().map(|g| g.path.clone()).collect();
        assert_eq!(to, only_other, "only the phone not on the server");
    } else {
        // Someone logging in: the phone on the server sees it there itself.
        let _carol = w.tt.person("carol");
        wait_alert(&w, "Carol's login", |c| c["body"] == "Carol logged in");
        std::thread::sleep(std::time::Duration::from_secs(2));
        let to: Vec<String> = alerts(&w).iter().map(|g| g.path.clone()).collect();
        assert_eq!(to, only_other, "only the phone not on the server");
        // A private message to the monitor reaches only the monitor: both
        // phones are told, the one on the server too (since 2026-11-18).
        set_prefs(&w, json!({ "logins": "none" }));
        w.push.apns.clear();
        let _bob = bob_says_privately(&w, "to the monitor");
        until("both phones told of the private message", 20, || {
            (alerts(&w).len() == 2).then_some(())
        });
    }
    w.d.delete(&format!("/v1/servers/{}/pause?install_id=phone-1", w.id))
        .expect(204);
    w.push.apns.clear();
    set_prefs(&w, json!({ "logins": "none" }));
    let _bob2 = bob_says_privately(&w, "both now");
    until("both phones", 20, || (alerts(&w).len() == 2).then_some(()));
}

#[test]
fn dev_builds_get_their_own_topic() {
    let w = world();
    w.d.put(
        "/v1/me/push",
        json!({ "apns_token": TOKEN, "install_id": "phone-1", "app_ref": "ref-1", "topic": "com.example.app.dev" }),
    )
    .expect(204);
    set_prefs(&w, json!({ "logins": "none" }));
    let _bob = bob_says_privately(&w, "dev");
    let (g, _) = wait_alert(&w, "the message", |c| c["category"] == "TTNG_PRIVATE_MESSAGE");
    assert_eq!(g.header("apns-topic"), Some("com.example.app.dev"));
    // A topic that isn't configured: the app's own.
    w.d.put(
        "/v1/me/push",
        json!({ "apns_token": TOKEN, "install_id": "phone-1", "app_ref": "ref-1", "topic": "com.evil.app" }),
    )
    .expect(204);
    w.push.apns.clear();
    let _bob2 = bob_says_privately(&w, "again");
    let (g, _) = wait_alert(&w, "the message", |c| c["category"] == "TTNG_PRIVATE_MESSAGE");
    assert_eq!(g.header("apns-topic"), Some("com.example.app"));
}

#[test]
fn a_phone_apple_says_is_gone_stops_getting_pushes() {
    let w = world();
    set_prefs(&w, json!({ "logins": "none" }));
    w.push
        .apns
        .answer_next("/3/device/", 410, r#"{"reason":"Unregistered"}"#);
    let _bob = bob_says_privately(&w, "one");
    until("the target marked gone", 20, || {
        let gone: Option<i64> =
            w.s.db()
                .query_row("SELECT gone_at FROM push_targets", [], |r| r.get(0))
                .unwrap();
        gone
    });
    assert_eq!(w.d.get("/v1/me")["has_push"], false);
    w.push.apns.clear();
    let _bob2 = bob_says_privately(&w, "two");
    std::thread::sleep(std::time::Duration::from_secs(3));
    assert!(alerts(&w).is_empty());
    // Registering again brings it back.
    w.d.put("/v1/me/push", json!({ "apns_token": TOKEN, "install_id": "phone-1" }))
        .expect(204);
    assert_eq!(w.d.get("/v1/me")["has_push"], true);
    // 400 BadDeviceToken means gone too; other failures don't.
    w.push.apns.answer_next("/3/device/", 500, "oops");
    let _bob3 = bob_says_privately(&w, "three");
    std::thread::sleep(std::time::Duration::from_secs(3));
    let gone: Option<i64> =
        w.s.db()
            .query_row("SELECT gone_at FROM push_targets", [], |r| r.get(0))
            .unwrap();
    assert!(gone.is_none(), "a server error isn't a gone phone");
    w.push
        .apns
        .answer_next("/3/device/", 400, r#"{"reason":"BadDeviceToken"}"#);
    let _bob4 = bob_says_privately(&w, "four");
    until("gone again", 20, || {
        let gone: Option<i64> =
            w.s.db()
                .query_row("SELECT gone_at FROM push_targets", [], |r| r.get(0))
                .unwrap();
        gone
    });
}

#[test]
fn android_phones_get_data_messages_from_google() {
    let w = world();
    w.d.put(
        "/v1/me/push",
        json!({ "fcm_token": "fcm-Token_1", "install_id": "android-1", "app_ref": "ref-a" }),
    )
    .expect(204);
    w.d.put("/v1/me/push", json!({ "install_id": "phone-1" })).expect(204);
    set_prefs(&w, json!({ "logins": "none" }));
    let _bob = bob_says_privately(&w, "to android");
    let g = until("Google's message", 20, || w.push.google().into_iter().next());
    assert_eq!(g.path, "/v1/projects/test-project/messages:send");
    assert_eq!(
        g.header("authorization").map(|a| a.to_lowercase()),
        Some("bearer fake-access".into())
    );
    let m = &g.body["message"];
    assert_eq!(m["token"], "fcm-Token_1");
    assert_eq!(m["android"]["priority"], "HIGH");
    assert!(m.get("notification").is_none(), "data only");
    let ttng: Value = serde_json::from_str(m["data"]["ttng"].as_str().unwrap()).unwrap();
    assert_eq!(ttng["ref"], "ref-a");
    let c = open_sealed(&w.key, ttng["sealed"].as_str().unwrap());
    assert_eq!(c["body"], "Private message from Bob: to android");
    assert!(!g.raw.contains("to android"));
    // The OAuth token came from the service account.
    let token_req = w.push.oauth.got().into_iter().next().unwrap();
    assert!(
        token_req
            .raw
            .contains("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer")
    );
    assert!(alerts(&w).is_empty(), "nothing to Apple for an Android phone");
    // Google's 404: gone.
    w.push
        .fcm
        .answer_next("messages:send", 404, r#"{"error":{"status":"NOT_FOUND"}}"#);
    let _bob2 = bob_says_privately(&w, "gone");
    until("marked gone", 20, || {
        let gone: Option<i64> =
            w.s.db()
                .query_row("SELECT gone_at FROM push_targets WHERE android = 1", [], |r| r.get(0))
                .unwrap();
        gone
    });
}

#[test]
fn sync_changes_wake_the_accounts_other_phones_silently() {
    if conformance::sync_gone() {
        return;
    }
    let push = PushFakes::start();
    let s = Service::with(Options {
        push: Some(push.clone()),
        ..Default::default()
    });
    let (a, _) = conformance::account::signed_in(&s, "sync@example.com");
    let other = conformance::account::sign_in(&s, "sync@example.com", "a good password", "install-2");
    let b = s.client_with(other["token"].as_str().unwrap());
    a.put(
        "/v1/me/push",
        json!({ "apns_token": "11".repeat(32), "install_id": "install-1" }),
    )
    .expect(204);
    b.put(
        "/v1/me/push",
        json!({ "apns_token": "22".repeat(32), "install_id": "install-2" }),
    )
    .expect(204);
    push.apns.clear();
    let r = a.post(
        "/v1/sync",
        json!({ "changes": [{ "kind": "setting", "key": "k", "base_rev": 0, "data": 1 }] }),
    );
    let g = until("the silent push", 10, || {
        push.apple().into_iter().find(|g| g.body["ttng"]["sync"].is_i64())
    });
    assert_eq!(
        g.path,
        format!("/3/device/{}", "22".repeat(32)),
        "only the other install"
    );
    assert_eq!(
        (g.header("apns-push-type"), g.header("apns-priority")),
        (Some("background"), Some("5"))
    );
    assert_eq!(g.body["aps"], json!({ "content-available": 1 }));
    assert_eq!(g.body["ttng"]["sync"], r["rev"]);
    std::thread::sleep(std::time::Duration::from_secs(1));
    assert_eq!(
        push.apple().iter().filter(|g| g.body["ttng"]["sync"].is_i64()).count(),
        1
    );
}

#[test]
fn phones_are_checked_silently_once_a_day() {
    let push = PushFakes::start();
    let mut s = Service::with(Options {
        push: Some(push.clone()),
        ..Default::default()
    });
    let (d, _) = register(&s, "x");
    d.put(
        "/v1/me/push",
        json!({ "apns_token": "33".repeat(32), "install_id": "i" }),
    )
    .expect(204);
    s.restart();
    let g = until("the check at start", 10, || {
        push.apple().into_iter().find(|g| g.path.ends_with(&"33".repeat(32)))
    });
    assert_eq!(g.body, json!({ "aps": { "content-available": 1 } }));
    assert_eq!(g.header("apns-push-type"), Some("background"));
    push.apns.clear();
    s.restart();
    std::thread::sleep(std::time::Duration::from_secs(2));
    assert!(push.apple().is_empty(), "checked already today");
    s.db()
        .execute("UPDATE push_targets SET checked = ?1", [now_ms() - DAY - 1])
        .unwrap();
    s.restart();
    until("checked again a day later", 10, || push.apple().into_iter().next());
}

#[test]
fn losing_a_server_for_a_minute_is_told_once() {
    let mut w = world();
    set_prefs(&w, json!({ "logins": "none" }));
    if old_bug("\"lost the server\" is pushed on every retry") {
        return;
    }
    w.tt.stop();
    wait_status(&w.d, w.id, "disconnected", 30);
    std::thread::sleep(std::time::Duration::from_secs(30));
    assert!(alerts(&w).is_empty(), "not before a minute");
    // Due a minute after the server was lost.
    let (_, c) = until("the outage", 45, || {
        alerts(&w)
            .into_iter()
            .map(|g| content(&w, &g))
            .find(|c| c["category"] == "TTNG_CONNECTION")
            .map(|c| ((), c))
    });
    assert!(
        c["body"]
            .as_str()
            .unwrap()
            .starts_with("Server connectivity: The monitor lost the server"),
        "{c}"
    );
    assert_eq!(c["data"]["event"], "connection_lost");
    std::thread::sleep(std::time::Duration::from_secs(10));
    assert_eq!(alerts(&w).len(), 1, "once for one outage");
}

#[test]
fn a_server_back_within_a_minute_isnt_told() {
    if old_bug("\"lost the server\" is pushed on every retry") {
        return;
    }
    let mut w = world();
    set_prefs(&w, json!({ "logins": "none" }));
    w.tt.stop();
    wait_status(&w.d, w.id, "disconnected", 30);
    w.tt.restart();
    wait_status(&w.d, w.id, "logged_in", 30);
    std::thread::sleep(std::time::Duration::from_secs(65));
    let late: Vec<Value> = alerts(&w).iter().map(|g| content(&w, g)).collect();
    assert!(late.is_empty(), "it came back in time: {late:#?}");
}
