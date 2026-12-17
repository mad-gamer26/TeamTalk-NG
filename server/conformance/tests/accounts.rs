//! NG Account: signing up, codes, signing in, locking, resetting and
//! changing passwords, sessions, signing out, exporting, deleting, and
//! claiming an install's monitors. Every rule and text in docs/spec.md
//! ("NG Account rules").

use conformance::account::{install, make, sign_in, signed_in};
use conformance::*;

const PW: &str = "a good password";

fn signup(c: &Client, email: &str, password: &str) -> Reply {
    c.post("/v1/account/signup", json!({ "email": email, "password": password }))
}

fn verify(c: &Client, email: &str, code: &str, install_id: &str) -> Reply {
    let mut body = json!({ "email": email, "code": code });
    for (k, v) in install(install_id).as_object().unwrap() {
        body[k] = v.clone();
    }
    c.post("/v1/account/verify", body)
}

fn net(n: u8) -> String {
    format!("10.9.{}.{n}", rand::random::<u8>())
}

// Signing up

#[test]
fn signing_up_mails_a_six_digit_code_with_the_right_words() {
    let s = Service::start();
    signup(&s.client(), "new@example.com", PW).expect(202);
    let mail = s.mails().pop().expect("a mail");
    let code = mail["code"].as_str().unwrap();
    assert!(code.len() == 6 && code.chars().all(|c| c.is_ascii_digit()), "{code}");
    assert_eq!(mail["to"], "new@example.com");
    assert_eq!(mail["purpose"], "signup");
    assert_eq!(mail["subject"], format!("{code} is your TeamTalk NG code"));
    assert_eq!(
        mail["body"],
        format!(
            "Your code to finish making your NG Account is:\n\n    {code}\n\nType it into TeamTalk NG. It works for 15 minutes.\n\nIf you didn't try to make an NG Account, you can ignore this email.\n"
        )
    );
}

#[test]
fn emails_are_trimmed_and_lower_cased_everywhere() {
    let s = Service::start();
    let r = make(&s, "  Mixed.Case@Example.COM ", PW, "i1");
    assert_eq!(r["account"]["email"], "mixed.case@example.com");
    sign_in(&s, "MIXED.case@example.com", PW, "i2").expect(200);
    signup(&s.client(), "mixed.CASE@example.com ", PW).expect_error(
        409,
        "There's already an NG Account with that email. Sign in instead, or reset its password.",
    );
}

#[test]
fn bad_emails_are_refused() {
    let s = Service::start();
    let long = format!("{}@example.com", "a".repeat(250));
    for bad in [
        "",
        "   ",
        "no-at-sign",
        "@example.com",
        "name@",
        "name@localhost",
        "name@.example.com",
        "name@example.com.",
        "two words@example.com",
        "tab\t@example.com",
        long.as_str(),
    ] {
        signup(&s.client().from_address(&net(1)), bad, PW)
            .expect_error(400, "Enter your email address, like name@example.com");
    }
    // 254 bytes is still fine.
    let ok = format!("{}@example.com", "a".repeat(254 - "@example.com".len()));
    assert_eq!(ok.len(), 254);
    signup(&s.client(), &ok, PW).expect(202);
}

#[test]
fn passwords_are_eight_to_two_hundred_characters() {
    let s = Service::start();
    let c = s.client();
    signup(&c, "a@example.com", "seven77").expect_error(400, "Choose a password of at least 8 characters");
    signup(&c, "a@example.com", "").expect_error(400, "Choose a password of at least 8 characters");
    signup(&c, "a@example.com", &"x".repeat(201)).expect_error(400, "That password is too long");
    // Characters, not bytes: eight letters with accents are enough.
    signup(&c, "a@example.com", "éééééééé").expect(202);
    signup(&c, "b@example.com", &"é".repeat(200)).expect(202);
    signup(&c, "c@example.com", "eight888").expect(202);
}

#[test]
fn an_existing_account_cant_sign_up_again() {
    let s = Service::start();
    make(&s, "taken@example.com", PW, "i1");
    signup(&s.client(), "taken@example.com", PW).expect_error(
        409,
        "There's already an NG Account with that email. Sign in instead, or reset its password.",
    );
}

#[test]
fn without_mail_accounts_cant_be_made_or_reset() {
    let s = Service::with(Options {
        mail: false,
        ..Default::default()
    });
    signup(&s.client(), "x@example.com", PW).expect_error(503, "NG Accounts are not available on this monitor yet");
    s.client()
        .post("/v1/account/forgot", json!({ "email": "x@example.com" }))
        .expect_error(503, "NG Accounts are not available on this monitor yet");
}

#[test]
fn codes_are_limited_per_email_and_per_network() {
    let s = Service::start();
    // Five per email in an hour (from any network).
    for i in 0..5 {
        signup(&s.client().from_address(&net(i)), "busy@example.com", PW).expect(202);
    }
    signup(&s.client().from_address(&net(9)), "busy@example.com", PW)
        .expect_error(429, "Too many codes asked for. Wait a while, then try again.");
    // Twenty per network.
    let c = s.client().from_address("10.200.0.1");
    for i in 0..20 {
        signup(&c, &format!("n{i}@example.com"), PW).expect(202);
    }
    signup(&c, "n20@example.com", PW).expect_error(429, "Too many codes asked for. Wait a while, then try again.");
    // Kept in memory: a restart forgets them.
    let mut s = s;
    s.restart();
    signup(&c, "n21@example.com", PW).expect(202);
}

#[test]
fn a_new_code_replaces_the_old_one() {
    let s = Service::start();
    let c = s.client();
    signup(&c, "twice@example.com", PW).expect(202);
    let first = s.last_code("twice@example.com", "signup").unwrap();
    signup(&c, "twice@example.com", "another password").expect(202);
    let second = s.last_code("twice@example.com", "signup").unwrap();
    if first != second {
        verify(&c, "twice@example.com", &first, "i")
            .expect_error(401, "That code is not right. Check the email and try again.");
    }
    verify(&c, "twice@example.com", &second, "i").expect(200);
    // The password is the one given with the code used.
    sign_in(&s, "twice@example.com", "another password", "i2").expect(200);
}

// Verifying

#[test]
fn a_wrong_code_counts_and_five_wrong_ones_use_it_up() {
    let s = Service::start();
    let c = s.client();
    signup(&c, "tries@example.com", PW).expect(202);
    let code = s.last_code("tries@example.com", "signup").unwrap();
    let wrong = if code == "000000" { "111111" } else { "000000" };
    for _ in 0..5 {
        verify(&c, "tries@example.com", wrong, "i")
            .expect_error(401, "That code is not right. Check the email and try again.");
    }
    verify(&c, "tries@example.com", &code, "i").expect_error(401, "That code has expired. Ask for a new one.");
    // Used up means gone: asking again works.
    signup(&c, "tries@example.com", PW).expect(202);
    let again = s.last_code("tries@example.com", "signup").unwrap();
    verify(&c, "tries@example.com", &again, "i").expect(200);
}

#[test]
fn codes_expire_after_fifteen_minutes_and_are_used_once() {
    let s = Service::start();
    let c = s.client();
    signup(&c, "late@example.com", PW).expect(202);
    let code = s.last_code("late@example.com", "signup").unwrap();
    s.db()
        .execute("UPDATE email_codes SET expires = ?1", [now_ms() - 1])
        .unwrap();
    verify(&c, "late@example.com", &code, "i").expect_error(401, "That code has expired. Ask for a new one.");
    // Deleted when found expired.
    let left: i64 = s
        .db()
        .query_row("SELECT COUNT(*) FROM email_codes", [], |r| r.get(0))
        .unwrap();
    assert_eq!(left, 0);
    // Fifteen minutes from asking.
    signup(&c, "late@example.com", PW).expect(202);
    let expires: i64 = s
        .db()
        .query_row("SELECT expires FROM email_codes", [], |r| r.get(0))
        .unwrap();
    assert!((expires - (now_ms() + 15 * MINUTE)).abs() < 10_000, "{expires}");
    let code = s.last_code("late@example.com", "signup").unwrap();
    verify(&c, "late@example.com", &format!("  {code} "), "i").expect(200);
    verify(&c, "late@example.com", &code, "i2").expect_error(401, "That code has expired. Ask for a new one.");
}

#[test]
fn verifying_without_a_code_asked_for() {
    let s = Service::start();
    verify(&s.client(), "never@example.com", "123456", "i")
        .expect_error(401, "That code has expired. Ask for a new one.");
    verify(&s.client(), "not an email", "123456", "i")
        .expect_error(400, "Enter your email address, like name@example.com");
}

#[test]
fn an_account_made_meanwhile_wins() {
    let s = Service::start();
    let c = s.client();
    signup(&c, "race@example.com", PW).expect(202);
    let code = s.last_code("race@example.com", "signup").unwrap();
    // The same email made into an account by another way in the meantime.
    let other = make(&s, "other@example.com", PW, "x");
    s.db()
        .execute(
            "UPDATE accounts SET email = 'race@example.com' WHERE id = ?1",
            [other["account"]["id"].as_i64().unwrap()],
        )
        .unwrap();
    verify(&c, "race@example.com", &code, "i")
        .expect_error(409, "There's already an NG Account with that email. Sign in instead.");
}

#[test]
fn the_signed_in_reply_and_the_account() {
    let s = Service::start();
    let r = make(&s, "me@example.com", PW, "install-a");
    for k in ["token", "session_id", "account", "device_id", "push_key"] {
        assert!(!r[k].is_null(), "{k} in {:?}", r.json);
    }
    let account = &r["account"];
    assert_eq!(account["email"], "me@example.com");
    assert!(account["id"].is_i64() && account["created"].is_i64());
    for secret in ["password_hash", "owner", "locked_until", "failed_logins"] {
        assert!(account.get(secret).is_none(), "{secret} is never sent");
    }
    use base64::Engine;
    let key = base64::engine::general_purpose::STANDARD
        .decode(r["push_key"].as_str().unwrap())
        .unwrap();
    assert_eq!(key.len(), 32);
    let c = s.client_with(r["token"].as_str().unwrap());
    let a = c.get("/v1/account");
    a.expect(200);
    assert_eq!(a["account"], *account);
    assert_eq!(a["session_id"], r["session_id"]);
    assert_eq!(a["device_id"], r["device_id"]);
    assert_eq!(a["sync_rev"], 0);
    assert_eq!(a["packs"], json!({ "used_bytes": 0, "limit_bytes": 250 * 1024 * 1024 }));
}

#[test]
fn install_fields_are_cleaned() {
    let s = Service::start();
    let c = s.client();
    signup(&c, "clean@example.com", PW).expect(202);
    let code = s.last_code("clean@example.com", "signup").unwrap();
    let r = c.post(
        "/v1/account/verify",
        json!({ "email": "clean@example.com", "code": code, "install_id": format!("a b/c_d-{}", "x".repeat(80)), "device_name": format!("  {}  ", "n".repeat(150)) }),
    );
    r.expect(200);
    let sessions = s.client_with(r["token"].as_str().unwrap()).get("/v1/account/sessions");
    let me = &sessions["sessions"][0];
    let id = me["install_id"].as_str().unwrap();
    assert!(id.starts_with("abcd-") && id.len() == 64, "{id}");
    assert_eq!(me["name"].as_str().unwrap().chars().count(), 100);
    // Empty ones get defaults.
    let r = s.client().post(
        "/v1/account/signin",
        json!({ "email": "clean@example.com", "password": PW }),
    );
    r.expect(200);
    let all = s.client_with(r["token"].as_str().unwrap()).get("/v1/account/sessions");
    let blank = all["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|x| x["current"] == true)
        .unwrap()
        .clone();
    assert_eq!(
        (blank["install_id"].as_str(), blank["name"].as_str()),
        (Some("unknown"), Some("iPhone"))
    );
}

// Signing in

#[test]
fn wrong_and_unknown_say_the_same() {
    let s = Service::start();
    make(&s, "real@example.com", PW, "i");
    sign_in(&s, "real@example.com", "not the password", "i2")
        .expect_error(401, "That email and password don't match an NG Account");
    sign_in(&s, "nobody@example.com", PW, "i2").expect_error(401, "That email and password don't match an NG Account");
    sign_in(&s, "bad email", PW, "i2").expect_error(400, "Enter your email address, like name@example.com");
}

#[test]
fn ten_wrong_passwords_lock_the_account_for_fifteen_minutes() {
    let s = Service::start();
    make(&s, "lock@example.com", PW, "i");
    for _ in 0..10 {
        sign_in(&s, "lock@example.com", "wrong password", "i2").expect(401);
    }
    sign_in(&s, "lock@example.com", PW, "i2").expect_error(
        429,
        "Too many wrong passwords. Wait 15 minutes, or reset your password.",
    );
    let until: i64 = s
        .db()
        .query_row("SELECT locked_until FROM accounts", [], |r| r.get(0))
        .unwrap();
    assert!((until - (now_ms() + 15 * MINUTE)).abs() < 10_000);
    // The count starts over with the lock.
    let failed: i64 = s
        .db()
        .query_row("SELECT failed_logins FROM accounts", [], |r| r.get(0))
        .unwrap();
    assert_eq!(failed, 0);
    s.db()
        .execute("UPDATE accounts SET locked_until = ?1", [now_ms() - 1])
        .unwrap();
    sign_in(&s, "lock@example.com", PW, "i2").expect(200);
}

#[test]
fn a_right_password_clears_the_failures() {
    let s = Service::start();
    make(&s, "clear@example.com", PW, "i");
    for _ in 0..9 {
        sign_in(&s, "clear@example.com", "wrong password", "x").expect(401);
    }
    sign_in(&s, "clear@example.com", PW, "x").expect(200);
    for _ in 0..9 {
        sign_in(&s, "clear@example.com", "wrong password", "x").expect(401);
    }
    sign_in(&s, "clear@example.com", PW, "x").expect(200);
}

#[test]
fn fifty_failures_from_one_network_wait() {
    let s = Service::start();
    make(&s, "net@example.com", PW, "i");
    let c = s.client().from_address("10.77.0.1");
    let try_in = |email: &str, pw: &str| {
        c.post(
            "/v1/account/signin",
            json!({ "email": email, "password": pw, "install_id": "z" }),
        )
    };
    for i in 0..50 {
        try_in(&format!("ghost{i}@example.com"), PW).expect(401);
    }
    try_in("ghost@example.com", PW).expect_error(429, "Too many tries. Wait a while, then try again.");
    try_in("net@example.com", "wrong password").expect_error(429, "Too many tries. Wait a while, then try again.");
    // A right password isn't a failure, so it still works.
    try_in("net@example.com", PW).expect(200);
}

#[test]
fn one_session_per_install() {
    let s = Service::start();
    let first = make(&s, "one@example.com", PW, "phone");
    let again = sign_in(&s, "one@example.com", PW, "phone");
    again.expect(200);
    s.client_with(first["token"].as_str().unwrap())
        .get("/v1/account")
        .expect_error(401, "You're signed out of your NG Account. Sign in again.");
    let other = sign_in(&s, "one@example.com", PW, "tablet");
    let list = s
        .client_with(other["token"].as_str().unwrap())
        .get("/v1/account/sessions");
    let installs: Vec<&str> = list["sessions"]
        .as_array()
        .unwrap()
        .iter()
        .map(|x| x["install_id"].as_str().unwrap())
        .collect();
    assert_eq!(installs.len(), 2, "{installs:?}");
    assert!(installs.contains(&"phone") && installs.contains(&"tablet"));
}

// Tokens

#[test]
fn missing_and_bad_tokens() {
    let s = Service::start();
    s.client()
        .get("/v1/account")
        .expect_error(401, "Sign in to your NG Account");
    s.client_with("not-a-token")
        .get("/v1/account")
        .expect_error(401, "You're signed out of your NG Account. Sign in again.");
    // A Monitor sign-up's token isn't an NG Account session.
    let (dev, _) = device::register(&s, "Phone");
    dev.get("/v1/account")
        .expect_error(401, "You're signed out of your NG Account. Sign in again.");
}

// Forgetting and resetting

#[test]
fn forgot_says_the_same_for_unknown_emails() {
    let s = Service::start();
    s.client()
        .post("/v1/account/forgot", json!({ "email": "nobody@example.com" }))
        .expect(202);
    assert!(s.mails().is_empty(), "no mail for an unknown email");
    s.client()
        .post("/v1/account/forgot", json!({ "email": "bad" }))
        .expect_error(400, "Enter your email address, like name@example.com");
}

#[test]
fn forgot_mails_a_reset_code() {
    let s = Service::start();
    make(&s, "fg@example.com", PW, "i");
    s.client()
        .post("/v1/account/forgot", json!({ "email": "FG@example.com" }))
        .expect(202);
    let mail = s.mails().pop().unwrap();
    let code = mail["code"].as_str().unwrap();
    assert_eq!(mail["purpose"], "reset");
    assert_eq!(
        mail["subject"],
        format!("{code} is your TeamTalk NG password reset code")
    );
    assert_eq!(
        mail["body"],
        format!(
            "Your code to choose a new NG Account password is:\n\n    {code}\n\nType it into TeamTalk NG. It works for 15 minutes.\n\nIf you didn't ask to reset your password, you can ignore this email; your password hasn't changed.\n"
        )
    );
}

#[test]
fn unknown_emails_count_against_the_limits_too() {
    let s = Service::start();
    let c = s.client().from_address("10.66.0.1");
    for _ in 0..5 {
        c.post("/v1/account/forgot", json!({ "email": "ghost@example.com" }))
            .expect(202);
    }
    // The sixth would be refused for a real account; for a ghost it still
    // says nothing, so nobody can tell.
    c.post("/v1/account/forgot", json!({ "email": "ghost@example.com" }))
        .expect(202);
}

#[test]
fn resetting_signs_out_everywhere_and_signs_this_install_in() {
    let s = Service::start();
    let a = make(&s, "rs@example.com", PW, "phone");
    let b = sign_in(&s, "rs@example.com", PW, "tablet");
    // Locked, too: a reset unlocks.
    for _ in 0..10 {
        sign_in(&s, "rs@example.com", "wrong password", "x");
    }
    s.client()
        .post("/v1/account/forgot", json!({ "email": "rs@example.com" }))
        .expect(202);
    let code = s.last_code("rs@example.com", "reset").unwrap();
    let reset = |code: &str, pw: &str| {
        s.client().post(
            "/v1/account/reset",
            json!({ "email": "rs@example.com", "code": code, "password": pw, "install_id": "laptop" }),
        )
    };
    // A bad new password is refused before the code is used.
    reset(&code, "short").expect_error(400, "Choose a password of at least 8 characters");
    reset("999999", "the new password").expect(401);
    let r = reset(&code, "the new password");
    r.expect(200);
    for old in [&a, &b] {
        s.client_with(old["token"].as_str().unwrap())
            .get("/v1/account")
            .expect(401);
    }
    s.client_with(r["token"].as_str().unwrap())
        .get("/v1/account")
        .expect(200);
    sign_in(&s, "rs@example.com", PW, "x").expect(401);
    sign_in(&s, "rs@example.com", "the new password", "x").expect(200);
}

#[test]
fn resetting_an_account_deleted_meanwhile() {
    let s = Service::start();
    let (c, _) = signed_in(&s, "gone@example.com");
    s.client()
        .post("/v1/account/forgot", json!({ "email": "gone@example.com" }))
        .expect(202);
    let code = s.last_code("gone@example.com", "reset").unwrap();
    // Deleting the account deletes its codes too.
    c.post("/v1/account/delete", json!({ "password": PW })).expect(204);
    s.client()
        .post(
            "/v1/account/reset",
            json!({ "email": "gone@example.com", "code": code, "password": "the new password" }),
        )
        .expect_error(401, "That code has expired. Ask for a new one.");
}

// Changing the password, signing out, sessions

#[test]
fn changing_the_password() {
    let s = Service::start();
    let (c, _) = signed_in(&s, "cp@example.com");
    let other = sign_in(&s, "cp@example.com", PW, "other");
    c.post(
        "/v1/account/password",
        json!({ "current": "wrong one!", "new": "the new password" }),
    )
    .expect_error(409, "Your current password isn't right");
    c.post("/v1/account/password", json!({ "current": PW, "new": "short" }))
        .expect_error(400, "Choose a password of at least 8 characters");
    c.post(
        "/v1/account/password",
        json!({ "current": PW, "new": "the new password" }),
    )
    .expect(204);
    c.get("/v1/account").expect(200);
    s.client_with(other["token"].as_str().unwrap())
        .get("/v1/account")
        .expect(401);
    sign_in(&s, "cp@example.com", "the new password", "x").expect(200);
}

#[test]
fn signing_out_and_ending_sessions() {
    let s = Service::start();
    let (c, me) = signed_in(&s, "so@example.com");
    let other = sign_in(&s, "so@example.com", PW, "tablet");
    let list = c.get("/v1/account/sessions");
    let sessions = list["sessions"].as_array().unwrap();
    assert_eq!(sessions.len(), 2);
    // Newest use first; mine marked current.
    assert_eq!(sessions.iter().filter(|x| x["current"] == true).count(), 1);
    let mine = sessions.iter().find(|x| x["current"] == true).unwrap();
    assert_eq!(mine["id"], me["session_id"]);
    for k in ["id", "install_id", "name", "created", "last_seen"] {
        assert!(!mine[k].is_null(), "{k}");
    }
    assert!(mine.get("account").is_none() && mine.get("token_hash").is_none());
    // Ending the other one.
    let other_id = other["session_id"].as_i64().unwrap();
    c.delete(&format!("/v1/account/sessions/{other_id}")).expect(204);
    s.client_with(other["token"].as_str().unwrap())
        .get("/v1/account")
        .expect(401);
    c.delete(&format!("/v1/account/sessions/{other_id}"))
        .expect_error(404, "That device is already signed out");
    // Another account's session is not mine to end.
    let (_, stranger) = signed_in(&s, "stranger@example.com");
    c.delete(&format!("/v1/account/sessions/{}", stranger["session_id"]))
        .expect_error(404, "That device is already signed out");
    // Signing out.
    c.post_empty("/v1/account/signout").expect(204);
    c.get("/v1/account").expect(401);
    c.post_empty("/v1/account/signout").expect(401);
}

#[test]
fn sessions_unused_for_four_hundred_days_end() {
    let mut s = Service::start();
    let (c, _) = signed_in(&s, "idle@example.com");
    s.db()
        .execute("UPDATE sessions SET last_seen = ?1", [now_ms() - 401 * DAY])
        .unwrap();
    s.restart();
    c.get("/v1/account").expect(401);
    let (c2, _) = signed_in(&s, "busy@example.com");
    s.db()
        .execute("UPDATE sessions SET last_seen = ?1", [now_ms() - 399 * DAY])
        .unwrap();
    s.restart();
    c2.get("/v1/account").expect(200);
}

#[test]
fn expired_codes_are_swept() {
    let mut s = Service::start();
    signup(&s.client(), "sweep@example.com", PW).expect(202);
    s.db()
        .execute("UPDATE email_codes SET expires = ?1", [now_ms() - 1])
        .unwrap();
    s.restart();
    let left: i64 = s
        .db()
        .query_row("SELECT COUNT(*) FROM email_codes", [], |r| r.get(0))
        .unwrap();
    assert_eq!(left, 0);
}

// Exporting and deleting

#[test]
fn the_export_leaves_passwords_out() {
    if conformance::sync_gone() {
        return;
    }
    let s = Service::start();
    let (c, _) = signed_in(&s, "ex@example.com");
    c.post(
        "/v1/sync",
        json!({ "changes": [{ "kind": "server", "key": "s1", "base_rev": 0, "data": { "name": "Home", "password": "pw1", "chanpasswd": "pw2", "certprivkeydata": "KEY", "ipaddr": "h" } }] }),
    )
    .expect(200);
    let r = c.get("/v1/account/export");
    r.expect(200);
    assert_eq!(
        r.header("content-disposition"),
        "attachment; filename=\"NG Account.json\""
    );
    for k in [
        "exported",
        "account",
        "devices",
        "monitored_servers",
        "synced",
        "sound_packs",
    ] {
        assert!(!r[k].is_null(), "{k} in {:?}", r.json);
    }
    assert_eq!(r["note"], "Passwords are left out of this file.");
    let data = &r["synced"][0]["data"];
    assert_eq!(data["name"], "Home");
    for f in ["password", "chanpasswd", "certprivkeydata"] {
        assert!(data.get(f).is_none(), "{f} left out");
    }
    assert!(!String::from_utf8_lossy(&r.bytes).contains("pw1"));
}

#[test]
fn deleting_the_account() {
    let s = Service::start();
    let (c, me) = signed_in(&s, "del@example.com");
    c.post("/v1/account/delete", json!({ "password": "wrong password" }))
        .expect_error(409, "That password isn't right");
    c.post("/v1/account/delete", json!({ "password": PW })).expect(204);
    c.get("/v1/account").expect(401);
    // Its sign-up (with its monitors) is gone too.
    let devices: i64 = s
        .db()
        .query_row(
            "SELECT COUNT(*) FROM devices WHERE id = ?1",
            [me["device_id"].as_i64().unwrap()],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(devices, 0);
    // The email can make a new account.
    make(&s, "del@example.com", PW, "again");
}

// Claiming an install's monitors

#[test]
fn verifying_with_a_claim_takes_the_installs_sign_up() {
    let s = Service::start();
    let (dev, reg) = device::register(&s, "Old phone");
    dev.patch("/v1/me", json!({ "name": "Kept" })).expect(204);
    let c = s.client();
    signup(&c, "claim@example.com", PW).expect(202);
    let code = s.last_code("claim@example.com", "signup").unwrap();
    let r = c.post(
        "/v1/account/verify",
        json!({ "email": "claim@example.com", "code": code, "install_id": "i", "claim_token": reg["token"] }),
    );
    r.expect(200);
    assert_eq!(
        r["device_id"], reg["device_id"],
        "the account owns the install's sign-up"
    );
    assert_eq!(r["push_key"], reg["push_key"]);
    // A sign-up already an account's can't be claimed again.
    signup(&c, "second@example.com", PW).expect(202);
    let code = s.last_code("second@example.com", "signup").unwrap();
    let r2 = c.post(
        "/v1/account/verify",
        json!({ "email": "second@example.com", "code": code, "install_id": "i", "claim_token": reg["token"] }),
    );
    r2.expect(200);
    assert_ne!(r2["device_id"], reg["device_id"]);
}

#[test]
fn signing_in_with_a_claim_merges_the_install_into_the_account() {
    let s = Service::start();
    let acct = make(&s, "merge@example.com", PW, "phone");
    let (dev, reg) = device::register(&s, "Other phone");
    let _ = dev;
    let r = s.client().post(
        "/v1/account/signin",
        json!({ "email": "merge@example.com", "password": PW, "install_id": "other", "claim_token": reg["token"] }),
    );
    r.expect(200);
    assert_eq!(r["device_id"], acct["device_id"]);
    // The install's own sign-up is gone (merged).
    s.client_with(reg["token"].as_str().unwrap()).get("/v1/me").expect(401);
}

#[test]
fn releasing_monitors_moves_them_to_a_sign_up_of_their_own() {
    if conformance::sync_gone() {
        return;
    }
    let s = Service::start();
    let (c, me) = signed_in(&s, "rel@example.com");
    let r = c.post_empty("/v1/account/release-monitors");
    r.expect(200);
    assert_ne!(r["device_id"], me["device_id"]);
    assert!(r["token"].is_string() && r["push_key"].is_string() && r["name"].is_string());
    let own = s.client_with(r["token"].as_str().unwrap());
    let d = own.get("/v1/me");
    d.expect(200);
    assert_eq!(d["name"], "Monitors from rel@example.com");
}
