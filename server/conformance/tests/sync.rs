//! NG Account sync: records with revisions, conflicts, limits, secrets
//! sealed at rest, deletions, and other installs being told
//! (docs/spec.md "Sync").

use conformance::account::{sign_in, signed_in};
use conformance::*;

fn change(kind: &str, key: &str, base: i64, data: Value) -> Value {
    json!({ "kind": kind, "key": key, "base_rev": base, "data": data })
}

fn push(c: &Client, changes: Vec<Value>) -> Reply {
    c.post("/v1/sync", json!({ "changes": changes }))
}

#[test]
fn a_new_record_then_an_edit_then_a_deletion() {
    if conformance::sync_gone() {
        return;
    }
    let s = Service::start();
    let (c, _) = signed_in(&s, "s@example.com");
    let r = push(&c, vec![change("server", "a", 0, json!({ "name": "A" }))]);
    r.expect(200);
    assert_eq!(r["rev"], 1);
    assert_eq!(r["conflicts"], json!([]));
    let applied = &r["applied"][0];
    assert_eq!(
        (
            applied["kind"].as_str(),
            applied["key"].as_str(),
            applied["rev"].as_i64()
        ),
        (Some("server"), Some("a"), Some(1))
    );
    assert_eq!(applied["deleted"], false);
    assert_eq!(applied["data"], json!({ "name": "A" }));
    assert!(applied["updated"].as_i64().unwrap() > 0);
    let r = push(&c, vec![change("server", "a", 1, json!({ "name": "A2" }))]);
    assert_eq!(r["rev"], 2);
    let r = push(
        &c,
        vec![json!({ "kind": "server", "key": "a", "base_rev": 2, "deleted": true })],
    );
    assert_eq!(r["rev"], 3);
    assert_eq!(r["applied"][0]["deleted"], true);
    assert!(
        r["applied"][0].get("data").is_none(),
        "no data for a deletion: {:?}",
        r.json
    );
    assert_eq!(c.get("/v1/account")["sync_rev"], 3);
}

#[test]
fn pulling_from_a_revision() {
    if conformance::sync_gone() {
        return;
    }
    let s = Service::start();
    let (c, _) = signed_in(&s, "p@example.com");
    push(
        &c,
        vec![
            change("server", "a", 0, json!({ "n": 1 })),
            change("setting", "b", 0, json!(true)),
            change("server", "c", 0, json!({ "n": 3 })),
        ],
    )
    .expect(200);
    push(
        &c,
        vec![json!({ "kind": "server", "key": "c", "base_rev": 3, "deleted": true })],
    )
    .expect(200);
    // From the start: deleted ones left out, oldest change first.
    let all = c.get("/v1/sync");
    all.expect(200);
    assert_eq!(all["rev"], 4);
    assert_eq!(all["reset"], false);
    let keys: Vec<&str> = all["records"]
        .as_array()
        .unwrap()
        .iter()
        .map(|r| r["key"].as_str().unwrap())
        .collect();
    assert_eq!(keys, ["a", "b"]);
    // From a revision: the deletion comes too.
    let since = c.get("/v1/sync?since=2");
    let recs = since["records"].as_array().unwrap();
    assert_eq!(recs.len(), 1);
    assert_eq!(
        (recs[0]["key"].as_str(), recs[0]["deleted"].as_bool()),
        (Some("c"), Some(true))
    );
    // Negative is the start; past the account's revision: started over.
    assert_eq!(c.get("/v1/sync?since=-5")["records"].as_array().unwrap().len(), 2);
    let ahead = c.get("/v1/sync?since=99");
    assert_eq!(ahead["reset"], true);
    assert_eq!(ahead["records"].as_array().unwrap().len(), 2);
    assert_eq!(c.get("/v1/sync?since=4")["records"], json!([]));
}

#[test]
fn a_stale_base_revision_is_a_conflict() {
    if conformance::sync_gone() {
        return;
    }
    let s = Service::start();
    let (c, _) = signed_in(&s, "c@example.com");
    push(&c, vec![change("server", "a", 0, json!({ "v": 1 }))]).expect(200);
    push(&c, vec![change("server", "a", 1, json!({ "v": 2 }))]).expect(200);
    // Made from revision 1 elsewhere: refused, the record as it is now sent back.
    let r = push(
        &c,
        vec![
            change("server", "a", 1, json!({ "v": "mine" })),
            change("server", "b", 0, json!({ "v": "b" })),
        ],
    );
    r.expect(200);
    assert_eq!(r["conflicts"].as_array().unwrap().len(), 1);
    assert_eq!(r["conflicts"][0]["data"], json!({ "v": 2 }));
    assert_eq!(r["conflicts"][0]["rev"], 2);
    // The rest still applied.
    assert_eq!(r["applied"].as_array().unwrap().len(), 1);
    assert_eq!(r["applied"][0]["key"], "b");
    assert_eq!(r["rev"], 3);
    // "New" for something that exists: a conflict.
    let r = push(&c, vec![change("server", "a", 0, json!({ "v": "again" }))]);
    assert_eq!(r["conflicts"][0]["key"], "a");
    // An edit of something that doesn't exist: dropped without a word.
    let r = push(&c, vec![change("server", "ghost", 5, json!({}))]);
    assert_eq!(
        (
            r["applied"].as_array().unwrap().len(),
            r["conflicts"].as_array().unwrap().len()
        ),
        (0, 0)
    );
    assert_eq!(r["rev"], 3);
}

#[test]
fn bad_changes_refuse_the_whole_push() {
    if conformance::sync_gone() {
        return;
    }
    let s = Service::start();
    let (c, _) = signed_in(&s, "b@example.com");
    let ok = change("server", "fine", 0, json!({}));
    let cases = [
        (change("thing", "k", 0, json!({})), "Nothing called \"thing\" is synced"),
        (
            change("server", "", 0, json!({})),
            "A synced record needs a key of up to 200 characters",
        ),
        (
            change("server", &"k".repeat(201), 0, json!({})),
            "A synced record needs a key of up to 200 characters",
        ),
        (change("server", "k", -1, json!({})), "A revision cannot be negative"),
        (
            json!({ "kind": "server", "key": "k", "base_rev": 0 }),
            "A synced record needs its data",
        ),
        (
            change("server", "k", 0, json!("not an object")),
            "A synced server is an object",
        ),
        (
            change("setting", "k", 0, json!("x".repeat(70_000))),
            "That record is too large to sync",
        ),
    ];
    for (bad, text) in cases {
        push(&c, vec![ok.clone(), bad]).expect_error(400, text);
    }
    assert_eq!(c.get("/v1/sync")["records"], json!([]), "nothing applied");
    // A key of 200 is fine; settings needn't be objects.
    push(
        &c,
        vec![
            change("server", &"k".repeat(200), 0, json!({})),
            change("setting", "s", 0, json!(42)),
        ],
    )
    .expect(200);
    // A deletion needs no data.
    push(
        &c,
        vec![json!({ "kind": "setting", "key": "s", "base_rev": 2, "deleted": true })],
    )
    .expect(200);
}

#[test]
fn at_most_five_hundred_changes_at_a_time() {
    if conformance::sync_gone() {
        return;
    }
    let s = Service::start();
    let (c, _) = signed_in(&s, "m@example.com");
    let many: Vec<Value> = (0..501)
        .map(|i| change("setting", &format!("k{i}"), 0, json!(i)))
        .collect();
    push(&c, many).expect_error(400, "Send at most 500 changes at a time");
    let ok: Vec<Value> = (0..500)
        .map(|i| change("setting", &format!("k{i}"), 0, json!(i)))
        .collect();
    push(&c, ok).expect(200);
}

#[test]
fn limits_per_kind_roll_back_the_whole_push() {
    if conformance::sync_gone() {
        return;
    }
    let s = Service::start();
    let (c, _) = signed_in(&s, "l@example.com");
    for chunk in 0..2 {
        let batch: Vec<Value> = (0..250)
            .map(|i| change("server", &format!("s{}", chunk * 250 + i), 0, json!({})))
            .collect();
        push(&c, batch).expect(200);
    }
    let r = push(
        &c,
        vec![
            change("setting", "fine", 0, json!(1)),
            change("server", "one-too-many", 0, json!({})),
        ],
    );
    r.expect_error(409, "An NG Account can sync at most 500 of these");
    assert_eq!(c.get("/v1/account")["sync_rev"], 500, "the setting rolled back too");
    // Deleted ones don't count.
    push(
        &c,
        vec![json!({ "kind": "server", "key": "s0", "base_rev": 1, "deleted": true })],
    )
    .expect(200);
    push(&c, vec![change("server", "fits-now", 0, json!({}))]).expect(200);
    // An edit of an existing one is fine at the limit.
    push(&c, vec![change("server", "s1", 2, json!({ "edited": true }))]).expect(200);
}

#[test]
fn secrets_are_sealed_at_rest_and_opened_when_read() {
    if conformance::sync_gone() {
        return;
    }
    let s = Service::start();
    let (c, _) = signed_in(&s, "x@example.com");
    let data = json!({ "name": "Home", "password": "hunter2", "chanpasswd": "chan-pw", "certprivkeydata": "PRIVATE", "empty": "" , "nickname": "plain"});
    let r = push(&c, vec![change("server", "home", 0, data.clone())]);
    // The reply has what was sent.
    assert_eq!(r["applied"][0]["data"], data);
    let stored: String = s
        .db()
        .query_row("SELECT data FROM sync_records", [], |r| r.get(0))
        .unwrap();
    for secret in ["hunter2", "chan-pw", "PRIVATE"] {
        assert!(!stored.contains(secret), "{secret} is sealed at rest: {stored}");
    }
    assert!(stored.contains("plain"));
    assert_eq!(c.get("/v1/sync")["records"][0]["data"], data);
    // Empty secrets stay empty.
    let r = push(&c, vec![change("server", "blank", 0, json!({ "password": "" }))]);
    r.expect(200);
    assert_eq!(c.get("/v1/sync?since=1")["records"][0]["data"]["password"], "");
}

#[test]
fn accounts_dont_see_each_others_records() {
    if conformance::sync_gone() {
        return;
    }
    let s = Service::start();
    let (a, _) = signed_in(&s, "a@example.com");
    let (b, _) = signed_in(&s, "b@example.com");
    push(&a, vec![change("server", "same-key", 0, json!({ "who": "a" }))]).expect(200);
    assert_eq!(b.get("/v1/sync")["records"], json!([]));
    // The same key is b's own record.
    let r = push(&b, vec![change("server", "same-key", 0, json!({ "who": "b" }))]);
    assert_eq!(r["rev"], 1);
    assert_eq!(a.get("/v1/sync")["records"][0]["data"]["who"], "a");
}

#[test]
fn the_body_may_be_up_to_eight_megabytes() {
    if conformance::sync_gone() {
        return;
    }
    let s = Service::start();
    let (c, _) = signed_in(&s, "big@example.com");
    // 200 records of about 30 KB: about 6 MB.
    let batch: Vec<Value> = (0..200)
        .map(|i| change("setting", &format!("k{i}"), 0, json!("y".repeat(30_000))))
        .collect();
    push(&c, batch).expect(200);
    let too_big: Vec<Value> = (0..300)
        .map(|i| change("setting", &format!("z{i}"), 0, json!("y".repeat(30_000))))
        .collect();
    assert_eq!(push(&c, too_big).status, 413);
}

#[test]
fn other_installs_hear_of_changes_but_not_the_one_that_made_them() {
    if conformance::sync_gone() {
        return;
    }
    let s = Service::start();
    let (a, _) = signed_in(&s, "ws@example.com");
    let other = sign_in(&s, "ws@example.com", "a good password", "install-2");
    let b = s.client_with(other["token"].as_str().unwrap());
    let mut a_ws = a.websocket("");
    let mut b_ws = b.websocket("");
    a_ws.until(5, "ready", |m| m["type"] == "ready");
    b_ws.until(5, "ready", |m| m["type"] == "ready");
    let r = push(&a, vec![change("setting", "k", 0, json!(1))]);
    let rev = r["rev"].as_i64().unwrap();
    let m = b_ws.until(5, "a sync notice", |m| m["type"] == "sync");
    assert_eq!(m["rev"], rev);
    assert!(
        a_ws.next(2).is_none_or(|m| m["type"] != "sync"),
        "not to the install that made it"
    );
    // A push that applies nothing tells nobody.
    push(&a, vec![change("setting", "k", 0, json!(2))]);
    assert!(b_ws.next(2).is_none_or(|m| m["type"] != "sync"));
}
