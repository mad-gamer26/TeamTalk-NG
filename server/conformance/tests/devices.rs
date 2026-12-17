//! Monitor sign-ups (devices): registering, tokens, names, preferences,
//! push registrations, merging, unpairing, going dormant and being swept,
//! and managing monitored servers without a TeamTalk server answering
//! (docs/spec.md "Monitor API", "Storage", "Monitor engine").

use conformance::device::register;
use conformance::*;

fn server(name: &str, port: u16) -> Value {
    json!({ "name": name, "host": "127.0.0.1", "tcp_port": port, "username": "u", "password": "secret-pw", "channel": "/Lobby/", "channel_password": "chan-pw" })
}

// Registering

#[test]
fn registering_gives_a_token_and_a_push_key() {
    let s = Service::start();
    let r = s
        .client()
        .post("/v1/register", json!({ "device_name": "  My iPhone  " }));
    r.expect(200);
    assert_eq!(r["api"], 1);
    assert_eq!(r["name"], s.name.as_str());
    let token = r["token"].as_str().unwrap();
    assert_eq!(token.len(), 43, "32 bytes, base64url without padding");
    use base64::Engine;
    assert_eq!(
        base64::engine::general_purpose::STANDARD
            .decode(r["push_key"].as_str().unwrap())
            .unwrap()
            .len(),
        32
    );
    let me = s.client_with(token).get("/v1/me");
    me.expect(200);
    assert_eq!(me["id"], r["device_id"]);
    assert_eq!(me["name"], "My iPhone");
    assert_eq!(
        (me["has_push"].as_bool(), me["dormant"].as_bool()),
        (Some(false), Some(false))
    );
    for k in ["prefs", "created", "last_seen"] {
        assert!(!me[k].is_null(), "{k}");
    }
    for secret in ["token_hash", "push_key", "token"] {
        assert!(me.json.get(secret).is_none(), "{secret} isn't sent");
    }
    // Only the token's hash is stored.
    let stored: String = s
        .db()
        .query_row("SELECT token_hash FROM devices", [], |r| r.get(0))
        .unwrap();
    use sha2::Digest;
    assert_eq!(stored, hex::encode(sha2::Sha256::digest(token.as_bytes())));
}

#[test]
fn names_default_and_are_cut() {
    let s = Service::start();
    let c = s.client();
    for (given, want) in [("", "iPhone"), ("   ", "iPhone")] {
        let r = c.post("/v1/register", json!({ "device_name": given }));
        assert_eq!(s.client_with(r["token"].as_str().unwrap()).get("/v1/me")["name"], want);
    }
    let r = c.post("/v1/register", json!({}));
    r.expect(200);
    let long = c.post("/v1/register", json!({ "device_name": "é".repeat(150) }));
    assert_eq!(
        s.client_with(long["token"].as_str().unwrap()).get("/v1/me")["name"]
            .as_str()
            .unwrap()
            .chars()
            .count(),
        100
    );
    // Renaming.
    let (d, _) = register(&s, "Old");
    d.patch("/v1/me", json!({ "name": "  New name " })).expect(204);
    assert_eq!(d.get("/v1/me")["name"], "New name");
}

#[test]
fn registrations_are_limited_per_network() {
    let mut s = Service::with(Options {
        limits: "registrations_per_address_per_hour = 3".into(),
        ..Default::default()
    });
    let c = s.client().from_address("10.3.3.3");
    for _ in 0..3 {
        c.post("/v1/register", json!({ "device_name": "x" })).expect(200);
    }
    c.post("/v1/register", json!({ "device_name": "x" }))
        .expect_error(429, "Too many new sign-ups from your network; try again later");
    s.client()
        .from_address("10.3.3.4")
        .post("/v1/register", json!({ "device_name": "x" }))
        .expect(200);
    s.restart();
    c.post("/v1/register", json!({ "device_name": "x" })).expect(200);
}

#[test]
fn tokens() {
    let s = Service::start();
    s.client()
        .get("/v1/me")
        .expect_error(401, "This device is not paired with the monitor");
    s.client_with("nope")
        .get("/v1/me")
        .expect_error(401, "This device is no longer paired with the monitor");
    s.client()
        .get("/v1/servers")
        .expect_error(401, "This device is not paired with the monitor");
    // An NG Account session is accepted too, as the account's sign-up.
    let (acct, me) = conformance::account::signed_in(&s, "both@example.com");
    let d = acct.get("/v1/me");
    d.expect(200);
    assert_eq!(d["id"], me["device_id"]);
}

#[test]
fn using_a_token_notes_when_it_was_last_seen_at_most_once_a_minute() {
    let s = Service::start();
    let (d, r) = register(&s, "x");
    let id = r["device_id"].as_i64().unwrap();
    s.db()
        .execute(
            "UPDATE devices SET last_seen = ?1 WHERE id = ?2",
            rusqlite::params![now_ms() - 30_000, id],
        )
        .unwrap();
    d.get("/v1/me");
    let seen: i64 = s
        .db()
        .query_row("SELECT last_seen FROM devices WHERE id = ?1", [id], |r| r.get(0))
        .unwrap();
    assert!(now_ms() - seen >= 29_000, "half a minute ago: not noted again");
    s.db()
        .execute(
            "UPDATE devices SET last_seen = ?1 WHERE id = ?2",
            rusqlite::params![now_ms() - 2 * MINUTE, id],
        )
        .unwrap();
    d.get("/v1/me");
    let seen: i64 = s
        .db()
        .query_row("SELECT last_seen FROM devices WHERE id = ?1", [id], |r| r.get(0))
        .unwrap();
    assert!(now_ms() - seen < 10_000, "two minutes ago: noted");
}

// Preferences

#[test]
fn preferences_have_defaults_and_keep_what_is_set() {
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let p = d.get("/v1/me/prefs");
    p.expect(200);
    assert_eq!(p["logins"], "all");
    assert_eq!(p["logouts"], "all");
    assert_eq!(p["private_messages"], true);
    assert_eq!(p["channel_messages"], "mentions");
    assert_eq!(p["broadcasts"], true);
    assert_eq!(p["connection"], true);
    assert_eq!(
        (
            p["watched"].clone(),
            p["mention_words"].clone(),
            p["muted_servers"].clone(),
            p["ignored"].clone()
        ),
        (json!([]), json!([]), json!([]), json!([]))
    );
    assert_eq!(p["muted_until"], Value::Null);
    // Missing fields take their defaults.
    let set = d.put(
        "/v1/me/prefs",
        json!({ "logins": "watched", "watched": ["Bob"], "channel_messages": "all", "muted_until": 5 }),
    );
    set.expect(200);
    assert_eq!(set["logins"], "watched");
    assert_eq!(set["logouts"], "all");
    let back = d.get("/v1/me/prefs");
    assert_eq!(back.json, set.json);
    // Unknown values are refused (the JSON doesn't fit).
    assert!(d.put("/v1/me/prefs", json!({ "logins": "sometimes" })).status >= 400);
}

// Push registrations

#[test]
fn push_registrations() {
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let token = "AB".repeat(32);
    d.put(
        "/v1/me/push",
        json!({ "apns_token": format!(" {token} "), "sandbox": true, "app_ref": "ref!", "install_id": "inst-1" }),
    )
    .expect(204);
    assert_eq!(d.get("/v1/me")["has_push"], true);
    let (stored, sandbox, app_ref, android): (String, bool, String, bool) = s
        .db()
        .query_row(
            "SELECT apns_token, sandbox, app_ref, android FROM push_targets",
            [],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
        )
        .unwrap();
    assert_eq!(stored, "ab".repeat(32), "trimmed and lower-cased");
    assert!(sandbox && !android);
    assert_eq!(app_ref, "ref", "only letters, digits and '-'");
    for bad in ["not hex", &"a".repeat(201)] {
        d.put("/v1/me/push", json!({ "apns_token": bad, "install_id": "x" }))
            .expect_error(400, "That is not an APNs device token");
    }
    d.put("/v1/me/push", json!({ "fcm_token": "bad token!", "install_id": "x" }))
        .expect_error(400, "That is not a Firebase token");
    // Android: Firebase's token, kept as it is (mixed case).
    d.put(
        "/v1/me/push",
        json!({ "fcm_token": "Fcm-Token:abc_DEF.123", "install_id": "android-1" }),
    )
    .expect(204);
    let fcm: (String, bool) = s
        .db()
        .query_row(
            "SELECT apns_token, android FROM push_targets WHERE install_id = 'android-1'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(fcm, ("Fcm-Token:abc_DEF.123".into(), true));
    // No token: that install's registration is removed.
    d.put("/v1/me/push", json!({ "install_id": "inst-1" })).expect(204);
    let left: i64 = s
        .db()
        .query_row(
            "SELECT COUNT(*) FROM push_targets WHERE install_id = 'inst-1'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(left, 0);
    // No install id: the app_ref is the install.
    d.put(
        "/v1/me/push",
        json!({ "apns_token": "cd".repeat(32), "app_ref": "only-ref" }),
    )
    .expect(204);
    let inst: String = s
        .db()
        .query_row(
            "SELECT install_id FROM push_targets WHERE apns_token = ?1",
            ["cd".repeat(32)],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(inst, "only-ref");
}

#[test]
fn a_device_token_belongs_to_one_registration() {
    let s = Service::start();
    let (a, _) = register(&s, "a");
    let (b, _) = register(&s, "b");
    let t = "ef".repeat(32);
    a.put("/v1/me/push", json!({ "apns_token": t, "install_id": "phone" }))
        .expect(204);
    b.put("/v1/me/push", json!({ "apns_token": t, "install_id": "phone" }))
        .expect(204);
    assert_eq!(a.get("/v1/me")["has_push"], false, "the token moved");
    assert_eq!(b.get("/v1/me")["has_push"], true);
    let rows: i64 = s
        .db()
        .query_row("SELECT COUNT(*) FROM push_targets", [], |r| r.get(0))
        .unwrap();
    assert_eq!(rows, 1);
}

#[test]
fn push_topics_are_kept_for_dev_builds() {
    let s = Service::start();
    let (d, _) = register(&s, "x");
    d.put(
        "/v1/me/push",
        json!({ "apns_token": "01".repeat(32), "install_id": "i", "topic": "com.example.app.dev; drop" }),
    )
    .expect(204);
    let topic: String = s
        .db()
        .query_row("SELECT topic FROM push_targets", [], |r| r.get(0))
        .unwrap();
    assert_eq!(topic, "com.example.app.devdrop", "only letters, digits, '.' and '-'");
}

// Merging and unpairing

#[test]
fn merging_another_sign_up() {
    let s = Service::start();
    let (a, ra) = register(&s, "a");
    let (b, rb) = register(&s, "b");
    let pa = a.post("/v1/servers", server("A's", 1));
    pa.expect(201);
    b.post("/v1/servers", server("B's", 2)).expect(201);
    b.put(
        "/v1/me/push",
        json!({ "apns_token": "aa".repeat(32), "install_id": "shared" }),
    )
    .expect(204);
    a.put(
        "/v1/me/push",
        json!({ "apns_token": "bb".repeat(32), "install_id": "shared" }),
    )
    .expect(204);
    a.post(
        "/v1/me/merge",
        json!({ "token": format!(" {} ", rb["token"].as_str().unwrap()) }),
    )
    .expect(204);
    let names: Vec<String> = a.get("/v1/servers")["servers"]
        .as_array()
        .unwrap()
        .iter()
        .map(|x| x["name"].as_str().unwrap().into())
        .collect();
    assert_eq!(names, ["A's", "B's"]);
    b.get("/v1/me").expect(401);
    // The same install registered on both: the merged one's registration wins.
    let tokens: Vec<String> = {
        let db = s.db();
        let mut st = db
            .prepare("SELECT apns_token FROM push_targets WHERE device_id = ?1")
            .unwrap();
        st.query_map([ra["device_id"].as_i64().unwrap()], |r| r.get(0))
            .unwrap()
            .map(Result::unwrap)
            .collect()
    };
    assert_eq!(tokens, ["aa".repeat(32)]);
    a.post("/v1/me/merge", json!({ "token": rb["token"] }))
        .expect_error(404, "That sign-up does not exist (it may be merged already)");
    a.post("/v1/me/merge", json!({ "token": ra["token"] })).expect(204);
}

#[test]
fn unpairing_a_plain_sign_up_forgets_it() {
    let s = Service::start();
    let (d, _) = register(&s, "x");
    d.post("/v1/servers", server("S", 1)).expect(201);
    d.put(
        "/v1/me/push",
        json!({ "apns_token": "cc".repeat(32), "install_id": "i" }),
    )
    .expect(204);
    d.delete("/v1/me").expect(204);
    d.get("/v1/me").expect(401);
    let servers: i64 = s
        .db()
        .query_row("SELECT COUNT(*) FROM servers", [], |r| r.get(0))
        .unwrap();
    assert_eq!(servers, 0);
    if !testing_old() {
        let tokens: i64 = s
            .db()
            .query_row("SELECT COUNT(*) FROM push_targets", [], |r| r.get(0))
            .unwrap();
        assert_eq!(tokens, 0, "its Apple device token goes too");
    }
}

#[test]
fn unpairing_an_accounts_sign_up_only_stops_its_monitoring() {
    let s = Service::start();
    let (acct, _) = conformance::account::signed_in(&s, "keep@example.com");
    acct.post("/v1/servers", server("S", 1)).expect(201);
    acct.delete("/v1/me").expect(204);
    acct.get("/v1/me").expect(200);
    assert_eq!(acct.get("/v1/servers")["servers"], json!([]));
    acct.get("/v1/account").expect(200);
}

// Dormant and swept sign-ups

#[test]
fn sign_ups_go_dormant_after_two_weeks_and_wake_when_used() {
    let mut s = Service::start();
    let (d, r) = register(&s, "sleepy");
    let id = r["device_id"].as_i64().unwrap();
    s.db()
        .execute(
            "UPDATE devices SET last_seen = ?1 WHERE id = ?2",
            rusqlite::params![now_ms() - 15 * DAY, id],
        )
        .unwrap();
    s.restart();
    let dormant: Option<i64> = s
        .db()
        .query_row("SELECT dormant_since FROM devices WHERE id = ?1", [id], |r| r.get(0))
        .unwrap();
    assert!(dormant.is_some(), "dormant after 14 days");
    let me = d.get("/v1/me");
    me.expect(200);
    let dormant: Option<i64> = s
        .db()
        .query_row("SELECT dormant_since FROM devices WHERE id = ?1", [id], |r| r.get(0))
        .unwrap();
    assert!(dormant.is_none(), "using it wakes it");
    // 13 days: still awake.
    s.db()
        .execute(
            "UPDATE devices SET last_seen = ?1 WHERE id = ?2",
            rusqlite::params![now_ms() - 13 * DAY, id],
        )
        .unwrap();
    s.restart();
    let dormant: Option<i64> = s
        .db()
        .query_row("SELECT dormant_since FROM devices WHERE id = ?1", [id], |r| r.get(0))
        .unwrap();
    assert!(dormant.is_none());
}

#[test]
fn a_sign_up_whose_phones_are_all_gone_sleeps_after_a_day() {
    let mut s = Service::start();
    let (d, r) = register(&s, "x");
    let id = r["device_id"].as_i64().unwrap();
    d.put(
        "/v1/me/push",
        json!({ "apns_token": "ab".repeat(32), "install_id": "i" }),
    )
    .expect(204);
    s.db()
        .execute(
            "UPDATE devices SET last_seen = ?1 WHERE id = ?2",
            rusqlite::params![now_ms() - 2 * DAY, id],
        )
        .unwrap();
    s.restart();
    let dormant: Option<i64> = s
        .db()
        .query_row("SELECT dormant_since FROM devices WHERE id = ?1", [id], |r| r.get(0))
        .unwrap();
    assert!(dormant.is_none(), "a phone still works");
    s.db()
        .execute("UPDATE push_targets SET gone_at = ?1", [now_ms()])
        .unwrap();
    s.restart();
    let dormant: Option<i64> = s
        .db()
        .query_row("SELECT dormant_since FROM devices WHERE id = ?1", [id], |r| r.get(0))
        .unwrap();
    assert!(dormant.is_some(), "every phone gone and a day without contact");
}

#[test]
fn sign_ups_unused_for_half_a_year_are_deleted_but_never_an_accounts() {
    let mut s = Service::start();
    let (_d, r) = register(&s, "old");
    let id = r["device_id"].as_i64().unwrap();
    let (_acct, me) = conformance::account::signed_in(&s, "acct@example.com");
    let owner = me["device_id"].as_i64().unwrap();
    s.db()
        .execute("UPDATE devices SET last_seen = ?1", [now_ms() - 181 * DAY])
        .unwrap();
    s.restart();
    let count = |i: i64| -> i64 {
        s.db()
            .query_row("SELECT COUNT(*) FROM devices WHERE id = ?1", [i], |r| r.get(0))
            .unwrap()
    };
    assert_eq!(count(id), 0, "deleted after 180 days");
    assert_eq!(count(owner), 1, "an NG Account's sign-up is never swept away");
}

// Monitored servers (no TeamTalk server answering)

#[test]
fn adding_reading_updating_and_removing_a_server() {
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let r = d.post("/v1/servers", server("Mine", 10333));
    r.expect(201);
    let id = r["id"].as_i64().unwrap();
    let list = d.get("/v1/servers");
    list.expect(200);
    assert!(list["seq"].is_i64());
    let one = &list["servers"][0];
    assert_eq!(one["id"], id);
    for k in [
        "name",
        "host",
        "tcp_port",
        "encrypted",
        "enabled",
        "nickname",
        "username",
        "status",
        "status_since",
        "server_name",
        "user_count",
        "unread_private_messages",
    ] {
        assert!(!one[k].is_null(), "{k} in {one}");
    }
    assert_eq!(
        (
            one["enabled"].as_bool(),
            one["user_count"].as_i64(),
            one["unread_private_messages"].as_i64()
        ),
        (Some(true), Some(0), Some(0))
    );
    // Its settings, without passwords.
    let cfg = d.get(&format!("/v1/servers/{id}/config"));
    cfg.expect(200);
    assert_eq!(
        (cfg["channel"].as_str(), cfg["username"].as_str()),
        (Some("/Lobby/"), Some("u"))
    );
    assert!(
        cfg.json.get("password").is_none()
            && cfg.json.get("channel_password").is_none()
            && cfg.json.get("owner").is_none()
    );
    assert!(!String::from_utf8_lossy(&cfg.bytes).contains("secret-pw"));
    // Passwords are sealed at rest.
    let stored: (String, String) = s
        .db()
        .query_row("SELECT password, channel_password FROM servers", [], |r| {
            Ok((r.get(0)?, r.get(1)?))
        })
        .unwrap();
    assert!(
        stored.0.starts_with("sealed:") && stored.1.starts_with("sealed:"),
        "{stored:?}"
    );
    // The view.
    let v = d.get(&format!("/v1/servers/{id}"));
    v.expect(200);
    assert_eq!(v["server"]["id"], id);
    assert!(v["state"]["channels"].is_array() && v["seq"].is_i64());
    // Updating; removing.
    d.put(
        &format!("/v1/servers/{id}"),
        json!({ "name": "Renamed", "host": " 127.0.0.1 ", "tcp_port": 10334 }),
    )
    .expect(204);
    let cfg = d.get(&format!("/v1/servers/{id}/config"));
    assert_eq!(
        (cfg["name"].as_str(), cfg["host"].as_str(), cfg["tcp_port"].as_i64()),
        (Some("Renamed"), Some("127.0.0.1"), Some(10334))
    );
    d.delete(&format!("/v1/servers/{id}")).expect(204);
    d.get(&format!("/v1/servers/{id}")).expect_error(404, "No such server");
    assert_eq!(d.get("/v1/servers")["servers"], json!([]));
}

#[test]
fn defaults_for_a_new_server() {
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let r = d.post("/v1/servers", json!({ "name": "N", "host": "127.0.0.1" }));
    r.expect(201);
    let cfg = d.get(&format!("/v1/servers/{}/config", r["id"]));
    assert_eq!(cfg["tcp_port"], 10333);
    assert_eq!(cfg["enabled"], true);
    assert_eq!(cfg["encrypted"], false);
    // Only the gender bits of the status mode are kept.
    let r = d.post(
        "/v1/servers",
        json!({ "name": "G", "host": "127.0.0.1", "status_mode": 256 | 2 | 4096 }),
    );
    assert_eq!(
        d.get(&format!("/v1/servers/{}/config", r["id"]))["status_mode"],
        256 | 4096
    );
    // Missing required fields.
    assert!(d.post("/v1/servers", json!({ "host": "127.0.0.1" })).status >= 400);
    assert!(d.post("/v1/servers", json!({ "name": "x" })).status >= 400);
}

#[test]
fn server_settings_are_checked() {
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let add = |v: Value| d.post("/v1/servers", v);
    add(json!({ "name": "x", "host": "   " })).expect_error(400, "The server address is missing");
    add(json!({ "name": "x", "host": "127.0.0.1", "tcp_port": 0 })).expect_error(400, "The TCP port is missing");
    add(json!({ "name": "n".repeat(101), "host": "127.0.0.1" })).expect_error(400, "A setting is too long");
    add(json!({ "name": "x", "host": "127.0.0.1", "nickname": "n".repeat(101) }))
        .expect_error(400, "A setting is too long");
    add(json!({ "name": "x", "host": format!("{}.example", "h".repeat(250)) }))
        .expect_error(400, "A setting is too long");
    add(json!({ "name": "é".repeat(100), "host": "127.0.0.1", "nickname": "é".repeat(100) })).expect(201);
    let r = add(json!({ "name": "x", "host": "no-such-host.invalid" }));
    assert_eq!(r.status, 400);
    assert!(r.error().contains("no-such-host.invalid"), "{}", r.error());
    assert!(add(json!({ "name": "x", "host": "127.0.0.1", "tcp_port": 70000 })).status >= 400);
}

#[test]
fn private_addresses_are_refused_unless_allowed() {
    let s = Service::with(Options {
        top: String::new(),
        ..Default::default()
    });
    // The suite's services allow private hosts; one that doesn't:
    let mut cfg = std::fs::read_to_string(s.path("ngmon.toml")).unwrap();
    cfg = cfg.replace("allow_private_hosts = true", "allow_private_hosts = false");
    std::fs::write(s.path("ngmon.toml"), cfg).unwrap();
    let mut s = s;
    s.restart();
    let (d, _) = register(&s, "x");
    for host in [
        "127.0.0.1",
        "10.0.0.1",
        "192.168.1.1",
        "localhost",
        "169.254.1.1",
        "100.64.0.1",
        "::1",
    ] {
        d.post("/v1/servers", json!({ "name": "x", "host": host }))
            .expect_error(
                400,
                &format!("{host} is a private or local address; the monitor can only reach servers on the internet"),
            );
    }
}

#[test]
fn limits_per_device_and_overall() {
    let s = Service::with(Options {
        limits: "servers_per_device = 2\nservers_total = 3".into(),
        ..Default::default()
    });
    let (a, _) = register(&s, "a");
    let (b, _) = register(&s, "b");
    a.post("/v1/servers", server("1", 1)).expect(201);
    a.post("/v1/servers", server("2", 2)).expect(201);
    a.post("/v1/servers", server("3", 3))
        .expect_error(409, "You can monitor up to 2 servers");
    b.post("/v1/servers", server("4", 4)).expect(201);
    b.post("/v1/servers", server("5", 5))
        .expect_error(409, "The monitor is full right now; try again later");
}

#[test]
fn updating_keeps_passwords_left_empty() {
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let id = d.post("/v1/servers", server("S", 1))["id"].as_i64().unwrap();
    let read = || -> (String, String) {
        let (p, c): (String, String) = s
            .db()
            .query_row("SELECT password, channel_password FROM servers", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .unwrap();
        (s.unseal(&p), s.unseal(&c))
    };
    assert_eq!(read(), ("secret-pw".into(), "chan-pw".into()));
    // Same channel, empty passwords: both kept.
    d.put(
        &format!("/v1/servers/{id}"),
        json!({ "name": "S", "host": "127.0.0.1", "tcp_port": 1, "channel": "/Lobby/" }),
    )
    .expect(204);
    assert_eq!(read(), ("secret-pw".into(), "chan-pw".into()));
    // New ones replace them.
    d.put(&format!("/v1/servers/{id}"), json!({ "name": "S", "host": "127.0.0.1", "tcp_port": 1, "channel": "/Lobby/", "password": "new-pw", "channel_password": "new-chan" })).expect(204);
    assert_eq!(read(), ("new-pw".into(), "new-chan".into()));
    // Another channel with an empty password: the old channel's password isn't kept.
    d.put(
        &format!("/v1/servers/{id}"),
        json!({ "name": "S", "host": "127.0.0.1", "tcp_port": 1, "channel": "/Other/" }),
    )
    .expect(204);
    assert_eq!(read(), ("new-pw".into(), String::new()));
    // Empty passwords are stored empty, not sealed.
    let raw: String = s
        .db()
        .query_row("SELECT channel_password FROM servers", [], |r| r.get(0))
        .unwrap();
    assert_eq!(raw, "");
}

#[test]
fn the_key_file_is_made_private() {
    let s = Service::start();
    use std::os::unix::fs::PermissionsExt;
    let mode = std::fs::metadata(s.path("secret.key")).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode, 0o600);
    use base64::Engine;
    let key = base64::engine::general_purpose::STANDARD
        .decode(std::fs::read_to_string(s.path("secret.key")).unwrap().trim())
        .unwrap();
    assert_eq!(key.len(), 32);
}

#[test]
fn others_servers_look_missing() {
    let s = Service::start();
    let (a, _) = register(&s, "a");
    let (b, _) = register(&s, "b");
    let id = a.post("/v1/servers", server("A's", 1))["id"].as_i64().unwrap();
    for r in [
        b.get(&format!("/v1/servers/{id}")),
        b.get(&format!("/v1/servers/{id}/config")),
        b.put(&format!("/v1/servers/{id}"), server("Mine", 1)),
        b.delete(&format!("/v1/servers/{id}")),
        b.post(
            &format!("/v1/servers/{id}/messages"),
            json!({ "to": "broadcast", "text": "hi" }),
        ),
        b.post(&format!("/v1/servers/{id}/actions"), json!({ "action": "leave" })),
        b.post_empty(&format!("/v1/servers/{id}/pause")),
        b.delete(&format!("/v1/servers/{id}/pause")),
        b.post(&format!("/v1/servers/{id}/admin"), json!({ "command": "querystats" })),
        b.get("/v1/servers/999999"),
    ] {
        r.expect_error(404, "No such server");
    }
    b.get(&format!("/v1/servers/{id}/conversations/1/messages"))
        .expect_error(404, "No such server");
    assert_eq!(b.get("/v1/servers")["servers"], json!([]));
    assert_eq!(b.get(&format!("/v1/events?server_id={id}"))["events"], json!([]));
}

#[test]
fn acting_on_a_server_the_monitor_isnt_logged_in_to() {
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let id = d.post("/v1/servers", server("Nobody home", 1))["id"].as_i64().unwrap();
    d.post(
        &format!("/v1/servers/{id}/messages"),
        json!({ "to": "broadcast", "text": "  " }),
    )
    .expect_error(400, "The message is empty");
    d.post(
        &format!("/v1/servers/{id}/messages"),
        json!({ "to": "broadcast", "text": "hi" }),
    )
    .expect_error(409, "The monitor is not logged in to that server right now");
    let r = d.post(&format!("/v1/servers/{id}/actions"), json!({ "action": "leave" }));
    assert!(r.status == 409 || r.status == 503, "{r:?}");
    d.post(&format!("/v1/servers/{id}/actions"), json!({ "action": "join" }))
        .expect_error(400, "Say which channel to join");
    d.post(
        &format!("/v1/servers/{id}/actions"),
        json!({ "action": "nickname", "nickname": "  " }),
    )
    .expect_error(400, "Enter a nickname");
    d.post(&format!("/v1/servers/{id}/admin"), json!({ "command": "shutdown" }))
        .expect_error(400, "shutdown is not a server management command");
    d.post(
        &format!("/v1/servers/{id}/admin"),
        json!({ "command": "delaccount", "params": { "password": "x" } }),
    )
    .expect_error(400, "delaccount does not take password");
    d.post(
        &format!("/v1/servers/{id}/admin"),
        json!({ "command": "delaccount", "params": { "username": { "nested": true } } }),
    )
    .expect_error(400, "username has the wrong kind of value");
    // Disabled: it says so.
    d.put(
        &format!("/v1/servers/{id}"),
        json!({ "name": "Off", "host": "127.0.0.1", "tcp_port": 1, "enabled": false }),
    )
    .expect(204);
    assert_eq!(d.get("/v1/servers")["servers"][0]["enabled"], false);
}

#[test]
fn events_and_conversations_start_empty() {
    let s = Service::start();
    let (d, _) = register(&s, "x");
    let e = d.get("/v1/events");
    e.expect(200);
    assert_eq!((e["events"].clone(), e["gap"].clone()), (json!([]), json!(false)));
    assert!(e["last_seq"].is_i64());
    assert_eq!(d.get("/v1/conversations")["conversations"], json!([]));
    assert_eq!(d.get("/v1/events?since=0&limit=0")["events"], json!([]));
}

// Moving a server to another Monitor

/// Export gives the owner a server with its passwords and private
/// conversations; import adds it elsewhere with that history (inactive:
/// the people's user IDs were the old Monitor's).
#[test]
fn a_server_moves_with_its_passwords_and_conversations() {
    if testing_old() {
        return;
    }
    let s = Service::start();
    let (from, _) = register(&s, "from");
    let mut input = server("Moving", 1);
    input["password"] = json!("pw secret");
    input["channel"] = json!("/Text/");
    input["channel_password"] = json!("chan secret");
    input["nickname"] = json!("Command Center");
    input["status_msg"] = json!("away");
    input["status_mode"] = json!(256);
    let id = {
        let r = from.post("/v1/servers", input);
        r.expect(201);
        r
    }["id"]
        .as_i64()
        .unwrap();
    {
        let db = s.db();
        db.execute("INSERT INTO conversations (server_id, user_id, nickname, username, started, active) VALUES (?1, 7, 'Ann', 'ann', 1000, 1)", [id]).unwrap();
        let cid = db.last_insert_rowid();
        for (i, (out, text)) in [(false, "hello"), (true, "hi Ann"), (false, "bye")].iter().enumerate() {
            db.execute(
                "INSERT INTO messages (conversation_id, server_id, outgoing, text, time, read) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                rusqlite::params![cid, id, out, text, 2000 + i as i64, i < 2],
            )
            .unwrap();
        }
    }
    // Only the owner exports it.
    let (stranger, _) = register(&s, "stranger");
    stranger.get(&format!("/v1/servers/{id}/export")).expect(404);
    let ex = from.get(&format!("/v1/servers/{id}/export"));
    ex.expect(200);
    let sv = &ex["server"];
    assert_eq!(
        (sv["password"].as_str(), sv["channel_password"].as_str()),
        (Some("pw secret"), Some("chan secret"))
    );
    assert_eq!(
        (
            sv["nickname"].as_str(),
            sv["channel"].as_str(),
            sv["status_msg"].as_str(),
            sv["status_mode"].as_i64()
        ),
        (Some("Command Center"), Some("/Text/"), Some("away"), Some(256))
    );
    let texts: Vec<&str> = ex["conversations"][0]["messages"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["text"].as_str().unwrap())
        .collect();
    assert_eq!(texts, ["hello", "hi Ann", "bye"], "oldest first");

    let (to, _) = register(&s, "to");
    let new_id = {
        let r = to.post(
            "/v1/servers/import",
            json!({ "server": ex["server"], "conversations": ex["conversations"] }),
        );
        r.expect(201);
        r
    }["id"]
        .as_i64()
        .unwrap();
    let back = to.get(&format!("/v1/servers/{new_id}/export"));
    let sv = &back["server"];
    assert_eq!(
        (
            sv["password"].as_str(),
            sv["channel_password"].as_str(),
            sv["nickname"].as_str()
        ),
        (Some("pw secret"), Some("chan secret"), Some("Command Center"))
    );
    let sealed: String = s
        .db()
        .query_row("SELECT password FROM servers WHERE id = ?1", [new_id], |r| r.get(0))
        .unwrap();
    assert!(sealed.starts_with("sealed:"), "stored encrypted, as added ones are");
    let convs = to.get("/v1/conversations");
    let c = &convs["conversations"].as_array().unwrap()[0];
    assert_eq!(
        (
            c["nickname"].as_str(),
            c["active"].as_bool(),
            c["unread"].as_i64(),
            c["last_text"].as_str()
        ),
        (Some("Ann"), Some(false), Some(1), Some("bye"))
    );
    let m = to.get(&format!("/v1/servers/{new_id}/conversations/{}/messages", c["id"]));
    let texts: Vec<&str> = m["messages"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["text"].as_str().unwrap())
        .collect();
    assert_eq!(texts.len(), 3);
    // Too much history is refused before anything is added.
    let many: Vec<Value> = (0..20_001)
        .map(|i| json!({ "outgoing": false, "text": "x", "time": i }))
        .collect();
    to.post(
        "/v1/servers/import",
        json!({ "server": server("Big", 2), "conversations": [{ "nickname": "N", "messages": many }] }),
    )
    .expect_error(400, "At most 20000 messages move with a server");
    assert_eq!(to.get("/v1/servers")["servers"].as_array().unwrap().len(), 1);
}
