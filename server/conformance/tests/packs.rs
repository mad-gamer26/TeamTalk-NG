//! Sound packs: backups, sounds (names, types, contents, limits),
//! publishing and versions, the catalog, downloads, installs, reports, and
//! the administrator's commands (docs/spec.md "Sound packs").

use conformance::account::signed_in;
use conformance::*;

fn wav(extra: usize) -> Vec<u8> {
    let mut v = b"RIFF\0\0\0\0WAVEfmt ".to_vec();
    v.extend(std::iter::repeat_n(0u8, 32 + extra));
    v
}

fn mp3() -> Vec<u8> {
    let mut v = b"ID3\x03\0\0\0\0\0\0".to_vec();
    v.extend([0xFF, 0xFB, 0x90, 0x64]);
    v.extend([0u8; 100]);
    v
}

fn upload(c: &Client, pack: &str, name: &str, bytes: Vec<u8>) -> Reply {
    c.raw(
        "PUT",
        &format!("/v1/packs/{pack}/files/{name}"),
        bytes,
        "application/octet-stream",
    )
}

/// A backed-up pack with one sound: its id.
fn pack_with_sound(c: &Client, local: &str) -> String {
    let p = c.post("/v1/packs", json!({ "local_id": local, "name": "My pack" }));
    p.expect(200);
    let id = p["id"].as_str().unwrap().to_owned();
    upload(c, &id, "logged_on.wav", wav(0)).expect(200);
    id
}

fn publish(c: &Client, id: &str) -> Reply {
    c.patch(
        &format!("/v1/packs/{id}"),
        json!({ "name": "My pack", "author": "Me", "public": true }),
    )
}

#[test]
fn backing_up_makes_one_private_pack_per_local_id() {
    let s = Service::start();
    let (c, _) = signed_in(&s, "p@example.com");
    let p = c.post(
        "/v1/packs",
        json!({ "local_id": "  own-1  ", "name": "  First\u{7}\npack " }),
    );
    p.expect(200);
    let id = p["id"].as_str().unwrap();
    assert_eq!(id.len(), 16, "12 random bytes, base64url: {id}");
    assert_eq!(p["local_id"], "own-1");
    assert_eq!(
        p["name"], "First\npack",
        "trimmed, control characters dropped except new lines"
    );
    assert_eq!(
        (p["public"].as_bool(), p["official"].as_bool(), p["hidden"].as_bool()),
        (Some(false), Some(false), Some(false))
    );
    assert_eq!(p["version"], "0", "the version is a string");
    assert_eq!((p["size"].as_i64(), p["installs"].as_i64()), (Some(0), Some(0)));
    assert_eq!(p["files"], json!([]));
    assert!(p.json.get("owner").is_none());
    // The same local pack again: the same one.
    let again = c.post("/v1/packs", json!({ "local_id": "own-1", "name": "Renamed" }));
    assert_eq!(again["id"], id);
    assert_eq!(again["name"], "First\npack", "not renamed by backing up again");
    c.post("/v1/packs", json!({ "local_id": "   ", "name": "x" }))
        .expect_error(400, "Say which of your packs this is");
    let mine = c.get("/v1/packs");
    assert_eq!(mine["packs"].as_array().unwrap().len(), 1);
    assert_eq!(
        (mine["used_bytes"].as_i64(), mine["limit_bytes"].as_i64()),
        (Some(0), Some(250 * 1024 * 1024))
    );
    // Names are cut to 80 characters.
    let long = c.post("/v1/packs", json!({ "local_id": "own-2", "name": "n".repeat(100) }));
    assert_eq!(long["name"].as_str().unwrap().chars().count(), 80);
}

#[test]
fn at_most_two_hundred_packs() {
    let s = Service::start();
    let (c, _) = signed_in(&s, "many@example.com");
    for i in 0..200 {
        c.post("/v1/packs", json!({ "local_id": format!("l{i}"), "name": "p" }))
            .expect(200);
    }
    c.post("/v1/packs", json!({ "local_id": "l200", "name": "p" }))
        .expect_error(409, "An NG Account can keep at most 200 sound packs");
    // An existing one can still be fetched.
    c.post("/v1/packs", json!({ "local_id": "l5", "name": "p" }))
        .expect(200);
}

#[test]
fn sound_names_types_and_contents() {
    let s = Service::start();
    let (c, _) = signed_in(&s, "n@example.com");
    let id = c.post("/v1/packs", json!({ "local_id": "a", "name": "A" }))["id"]
        .as_str()
        .unwrap()
        .to_owned();
    upload(&c, &id, "logged_on", wav(0)).expect_error(400, "A sound file needs its extension, like .wav");
    upload(&c, &id, "applause.wav", wav(0)).expect_error(400, "A sound pack has no sound called \"applause\"");
    upload(&c, &id, "Logged_On.wav", wav(0)).expect_error(400, "A sound pack has no sound called \"Logged_On\"");
    upload(&c, &id, "logged_on.ogg", wav(0)).expect_error(400, "Sounds can be MP3, WAV, CAF, AIFF, M4A or AAC files");
    upload(&c, &id, "logged_on.wav", vec![]).expect_error(400, "logged_on.wav isn't a WAV sound");
    upload(&c, &id, "logged_on.wav", mp3()).expect_error(400, "logged_on.wav isn't a WAV sound");
    upload(&c, &id, "logged_on.mp3", wav(0)).expect_error(400, "logged_on.mp3 isn't a MP3 sound");
    // Every kind it knows, by its contents.
    let caf = b"caff\0\x01\0\0".to_vec();
    let mut aiff = b"FORM\0\0\0\0AIFF".to_vec();
    aiff.extend([0u8; 20]);
    let mut aifc = b"FORM\0\0\0\0AIFC".to_vec();
    aifc.extend([0u8; 20]);
    let mut m4a = b"\0\0\0\x20ftypM4A ".to_vec();
    m4a.extend([0u8; 20]);
    let adts = vec![0xFF, 0xF1, 0x50, 0x80, 0, 0, 0];
    let frame = vec![0xFF, 0xFB, 0x90, 0x64, 0, 0];
    for (name, bytes) in [
        ("logged_off.caf", caf),
        ("newuser.aiff", aiff.clone()),
        ("removeuser.aif", aifc),
        ("serverlost.m4a", m4a.clone()),
        ("user_msg.aac", adts),
        ("user_msg_sent.aac", m4a),
        ("typing.mp3", frame),
        ("channel_msg.mp3", mp3()),
        ("on.wav", wav(0)),
        ("off.wav", wav(0)),
        ("interceptEnd.wav", wav(0)),
    ] {
        upload(&c, &id, name, bytes).expect(200);
    }
    // The extension is stored in lower case.
    let p = upload(&c, &id, "hotkey.WAV", wav(0));
    p.expect(200);
    let names: Vec<&str> = p["files"]
        .as_array()
        .unwrap()
        .iter()
        .map(|f| f["name"].as_str().unwrap())
        .collect();
    assert!(names.contains(&"hotkey.wav"), "{names:?}");
    let mut sorted = names.clone();
    sorted.sort();
    assert_eq!(names, sorted, "files listed by name");
}

#[test]
fn one_file_per_sound_and_its_hash() {
    let s = Service::start();
    let (c, _) = signed_in(&s, "h@example.com");
    let id = pack_with_sound(&c, "a");
    let p = upload(&c, &id, "logged_on.mp3", mp3());
    let files = p["files"].as_array().unwrap();
    assert_eq!(files.len(), 1, "the MP3 replaced the WAV: {files:?}");
    let f = &files[0];
    assert_eq!(f["name"], "logged_on.mp3");
    use sha2::Digest;
    assert_eq!(f["hash"], hex::encode(sha2::Sha256::digest(mp3())));
    assert_eq!(f["size"], mp3().len() as i64);
    assert_eq!(p["size"], mp3().len() as i64);
    // Stored once by hash on disk.
    let h = f["hash"].as_str().unwrap();
    assert!(s.path(format!("packs/{}/{}", &h[..2], h)).exists());
}

#[test]
fn size_limits() {
    let s = Service::start();
    let (c, _) = signed_in(&s, "big@example.com");
    let id = c.post("/v1/packs", json!({ "local_id": "a", "name": "A" }))["id"]
        .as_str()
        .unwrap()
        .to_owned();
    let mb = 1024 * 1024;
    // One file over 25 MiB doesn't get through the body limit (26 MiB)
    // or the pack limit.
    let over = upload(&c, &id, "logged_on.wav", wav(25 * mb));
    assert!(over.status == 409 || over.status == 413, "{over:?}");
    if over.status == 409 {
        over.expect_error(409, "A sound pack can be at most 25 MB");
    }
    // A pack's sounds together at most 25 MiB.
    upload(&c, &id, "logged_on.wav", wav(13 * mb)).expect(200);
    upload(&c, &id, "logged_off.wav", wav(13 * mb)).expect_error(409, "A sound pack can be at most 25 MB");
    // Replacing a sound: the old one's size isn't counted.
    upload(&c, &id, "logged_on.wav", wav(20 * mb)).expect(200);
    // Bodies over 26 MiB are refused by size.
    assert_eq!(upload(&c, &id, "logged_off.wav", wav(27 * mb)).status, 413);
}

#[test]
fn an_account_holds_at_most_250_megabytes() {
    let s = Service::start();
    let (c, _) = signed_in(&s, "full@example.com");
    let mb = 1024 * 1024;
    // Ten packs of 24 MiB (each sound different, so stored apart).
    for i in 0..10 {
        let id = c.post("/v1/packs", json!({ "local_id": format!("p{i}"), "name": "P" }))["id"]
            .as_str()
            .unwrap()
            .to_owned();
        upload(&c, &id, "logged_on.wav", wav(12 * mb + i)).expect(200);
        upload(&c, &id, "logged_off.wav", wav(12 * mb + 100 + i)).expect(200);
    }
    let id = c.post("/v1/packs", json!({ "local_id": "p10", "name": "P" }))["id"]
        .as_str()
        .unwrap()
        .to_owned();
    upload(&c, &id, "logged_on.wav", wav(9 * mb)).expect(200);
    upload(&c, &id, "logged_off.wav", wav(2 * mb))
        .expect_error(409, "Your NG Account's sound packs can take at most 250 MB");
    let usage = c.get("/v1/packs");
    assert!(usage["used_bytes"].as_i64().unwrap() > 245 * mb as i64);
}

#[test]
fn only_the_owner_changes_a_pack() {
    let s = Service::start();
    let (a, _) = signed_in(&s, "a@example.com");
    let (b, _) = signed_in(&s, "b@example.com");
    let id = pack_with_sound(&a, "x");
    for r in [
        b.patch(&format!("/v1/packs/{id}"), json!({ "name": "Mine now" })),
        upload(&b, &id, "logged_off.wav", wav(0)),
        b.delete(&format!("/v1/packs/{id}/files/logged_on.wav")),
        b.delete(&format!("/v1/packs/{id}")),
        a.patch("/v1/packs/nonexistent", json!({})),
    ] {
        r.expect_error(404, "You have no sound pack like that");
    }
    // A private pack can't be read by others or without a token.
    b.get(&format!("/v1/packs/{id}/files/logged_on.wav"))
        .expect_error(404, "There's no sound pack like that");
    s.client()
        .get(&format!("/v1/packs/{id}/pack.zip"))
        .expect_error(404, "There's no sound pack like that");
    a.get(&format!("/v1/packs/{id}/files/logged_on.wav")).expect(200);
}

#[test]
fn publishing_needs_a_name_an_author_and_sounds() {
    let s = Service::start();
    let (c, _) = signed_in(&s, "pub@example.com");
    let empty = c.post("/v1/packs", json!({ "local_id": "e", "name": "" }))["id"]
        .as_str()
        .unwrap()
        .to_owned();
    c.patch(&format!("/v1/packs/{empty}"), json!({ "public": true }))
        .expect_error(400, "Give the pack a name before publishing it");
    c.patch(&format!("/v1/packs/{empty}"), json!({ "name": "  ", "public": true }))
        .expect_error(400, "Give the pack a name before publishing it");
    c.patch(
        &format!("/v1/packs/{empty}"),
        json!({ "name": "Named", "public": true }),
    )
    .expect_error(400, "Say who made the pack (the name people see) before publishing it");
    c.patch(
        &format!("/v1/packs/{empty}"),
        json!({ "name": "Named", "author": "Me", "public": true }),
    )
    .expect_error(400, "Back up the pack's sounds before publishing it");
    let id = pack_with_sound(&c, "f");
    let p = c.patch(
        &format!("/v1/packs/{id}"),
        json!({ "name": " Shown ", "author": "a".repeat(70), "description": "d".repeat(1100), "public": true }),
    );
    p.expect(200);
    assert_eq!(p["public"], true);
    assert_eq!(p["version"], "1", "version 1 when first published");
    assert_eq!(p["name"], "Shown");
    assert_eq!(p["author"].as_str().unwrap().chars().count(), 60);
    assert_eq!(p["description"].as_str().unwrap().chars().count(), 1000);
    // Missing fields stay as they are.
    let p = c.patch(&format!("/v1/packs/{id}"), json!({ "description": "new" }));
    assert_eq!(
        (p["name"].as_str(), p["public"].as_bool(), p["description"].as_str()),
        (Some("Shown"), Some(true), Some("new"))
    );
}

#[test]
fn versions_follow_sound_changes_of_published_packs() {
    let s = Service::start();
    let (c, _) = signed_in(&s, "v@example.com");
    let id = pack_with_sound(&c, "v");
    // Private: sounds change, the version doesn't.
    upload(&c, &id, "logged_off.wav", wav(1)).expect(200);
    assert_eq!(c.get("/v1/packs")["packs"][0]["version"], "0");
    assert_eq!(publish(&c, &id)["version"], "1");
    // Within five minutes of a new version: part of it.
    let p = upload(&c, &id, "newuser.wav", wav(2));
    assert_eq!(p["version"], "1");
    // After five minutes: a new version.
    s.db()
        .execute("UPDATE packs SET versioned = ?1", [now_ms() - 6 * MINUTE])
        .unwrap();
    let p = upload(&c, &id, "removeuser.wav", wav(3));
    assert_eq!(p["version"], "2");
    s.db()
        .execute("UPDATE packs SET versioned = ?1", [now_ms() - 6 * MINUTE])
        .unwrap();
    let p = c.delete(&format!("/v1/packs/{id}/files/removeuser.wav"));
    assert_eq!(p["version"], "3", "removing a sound is a change too");
    // Removing a sound it doesn't have changes nothing.
    let p = c.delete(&format!("/v1/packs/{id}/files/typing.wav"));
    p.expect(200);
    assert_eq!(p["version"], "3");
    if testing_old() {
        // Unpublished and published again: a new version only if the sounds changed.
        c.patch(&format!("/v1/packs/{id}"), json!({ "public": false }))
            .expect(200);
        assert_eq!(publish(&c, &id)["version"], "3");
        c.patch(&format!("/v1/packs/{id}"), json!({ "public": false }))
            .expect(200);
        upload(&c, &id, "typing.wav", wav(4)).expect(200);
        assert_eq!(publish(&c, &id)["version"], "4");
    } else {
        // Withdrawn: gone from the service (it keeps only published packs);
        // published again, a new pack.
        let w = c.patch(&format!("/v1/packs/{id}"), json!({ "public": false }));
        w.expect(200);
        assert_eq!(w["public"], false);
        assert_eq!(c.get("/v1/packs")["packs"], json!([]), "nothing kept");
        c.get(&format!("/v1/packs/{id}/pack.zip")).expect(404);
        let again = pack_with_sound(&c, "v");
        assert_ne!(again, id, "a new pack");
        assert_eq!(publish(&c, &again)["version"], "1");
    }
}

/// Packs never published for a day (an upload not finished, or an older
/// app's private backup) are deleted; published and hidden ones stay.
#[test]
fn unpublished_packs_are_deleted_after_a_day() {
    if testing_old() {
        return;
    }
    let s = Service::start();
    let (c, _) = signed_in(&s, "draft@example.com");
    let draft = pack_with_sound(&c, "draft");
    let fresh = pack_with_sound(&c, "fresh");
    let published = pack_with_sound(&c, "pub");
    publish(&c, &published).expect(200);
    let hidden = pack_with_sound(&c, "hid");
    publish(&c, &hidden).expect(200);
    let (ok, out) = s.command(&["pack", "hide", &hidden]);
    assert!(ok, "{out}");
    let old = now_ms() - 25 * 60 * MINUTE;
    for id in [&draft, &published, &hidden] {
        s.db()
            .execute(
                "UPDATE packs SET updated = ?1 WHERE id = ?2",
                rusqlite::params![old, id],
            )
            .unwrap();
    }
    let (ok, out) = s.command(&["sweep"]);
    assert!(ok, "{out}");
    let left: Vec<String> = c.get("/v1/packs")["packs"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| p["id"].as_str().unwrap().to_owned())
        .collect();
    assert!(!left.contains(&draft), "the day-old draft went: {left:?}");
    for keep in [&fresh, &published, &hidden] {
        assert!(left.contains(keep), "{keep} stays: {left:?}");
    }
}

#[test]
fn blocking_an_account_unpublishes_its_packs_and_stops_publishing() {
    let s = Service::start();
    let (c, me) = signed_in(&s, "blk@example.com");
    let published = pack_with_sound(&c, "a");
    publish(&c, &published).expect(200);
    let (ok, out) = s.command(&["account", "block", &me["account"]["id"].to_string()]);
    assert!(ok, "{out}");
    // Its published pack is taken out of the catalog at once (the new
    // service hides it, for the administrator; the old one unpublished it).
    assert_eq!(s.client().get("/v1/catalog")["packs"], json!([]));
    if testing_old() {
        assert_eq!(c.get("/v1/packs")["packs"][0]["public"], false);
    } else {
        assert_eq!(c.get("/v1/packs")["packs"][0]["hidden"], true);
    }
    let other = pack_with_sound(&c, "b");
    publish(&c, &other).expect_error(409, "This NG Account can't publish sound packs");
    if testing_old() {
        publish(&c, &published).expect_error(409, "This NG Account can't publish sound packs");
    }
    // Other changes still work.
    c.patch(
        &format!("/v1/packs/{published}"),
        json!({ "description": "still mine" }),
    )
    .expect(200);
    let (ok, out) = s.command(&["account", "unblock", &me["account"]["id"].to_string()]);
    assert!(ok, "{out}");
    // Unblocking doesn't publish anything again.
    assert_eq!(s.client().get("/v1/catalog")["packs"], json!([]));
    publish(&c, &other).expect(200);
    let (ok, out) = s.command(&["account", "block", "999999"]);
    assert!(!ok && out.contains("There is no account 999999"), "{out}");
}

#[test]
fn the_catalog_lists_published_packs() {
    let s = Service::start();
    let (c, _) = signed_in(&s, "cat@example.com");
    let a = pack_with_sound(&c, "a");
    c.patch(
        &format!("/v1/packs/{a}"),
        json!({ "name": "Alpha 100%_done", "author": "Ann", "description": "first", "public": true }),
    )
    .expect(200);
    let b = pack_with_sound(&c, "b");
    c.patch(
        &format!("/v1/packs/{b}"),
        json!({ "name": "Beta", "author": "Bob", "description": "second", "public": true }),
    )
    .expect(200);
    let _private = pack_with_sound(&c, "c");
    let list = s.client().get("/v1/catalog");
    list.expect(200);
    let packs = list["packs"].as_array().unwrap();
    assert_eq!(packs.len(), 2);
    // Newest change first.
    assert_eq!(packs[0]["id"], b.as_str());
    let p = &packs[1];
    for k in [
        "id",
        "name",
        "author",
        "description",
        "version",
        "official",
        "installs",
        "updated",
        "size",
        "files",
    ] {
        assert!(!p[k].is_null(), "{k}");
    }
    assert_eq!(p["download_path"], format!("/v1/packs/{a}/pack.zip"));
    for hidden in ["local_id", "public", "hidden", "created", "owner"] {
        assert!(p.get(hidden).is_none(), "{hidden} isn't in the catalog");
    }
    // Searching name, author and description; % and _ are themselves.
    let q = |q: &str| -> Vec<String> {
        s.client().get(&format!("/v1/catalog?q={q}"))["packs"]
            .as_array()
            .unwrap()
            .iter()
            .map(|p| p["name"].as_str().unwrap().to_owned())
            .collect()
    };
    assert_eq!(q("ann"), ["Alpha 100%_done"]);
    assert_eq!(q("SECOND"), ["Beta"]);
    assert_eq!(q("100%25_"), ["Alpha 100%_done"]);
    assert!(q("%25").len() == 1, "a literal percent");
    assert!(q("_").len() == 1, "a literal underscore");
    assert!(q("nothing").is_empty());
    // Popular: most installs first.
    s.client().post_empty(&format!("/v1/catalog/{a}/installed")).expect(204);
    let popular = s.client().get("/v1/catalog?sort=popular");
    assert_eq!(popular["packs"][0]["id"], a.as_str());
    // Hidden by an administrator: gone from the catalog and from downloads.
    s.command(&["pack", "hide", &a]);
    assert_eq!(s.client().get("/v1/catalog")["packs"].as_array().unwrap().len(), 1);
    s.client()
        .get(&format!("/v1/packs/{a}/pack.zip"))
        .expect_error(404, "There's no sound pack like that");
    c.get(&format!("/v1/packs/{a}/pack.zip")).expect(200);
    s.command(&["pack", "show", &a]);
    // Official ones first.
    s.command(&["pack", "official", &a]);
    let list = s.client().get("/v1/catalog");
    assert_eq!(list["packs"][0]["id"], a.as_str());
    assert_eq!(list["packs"][0]["official"], true);
    s.command(&["pack", "official", &a, "--off"]);
    assert_eq!(s.client().get("/v1/catalog")["packs"][0]["id"], b.as_str());
}

#[test]
fn downloads_have_their_types_and_names() {
    let s = Service::start();
    let (c, _) = signed_in(&s, "dl@example.com");
    let id = pack_with_sound(&c, "a");
    upload(&c, &id, "logged_off.mp3", mp3()).expect(200);
    c.patch(
        &format!("/v1/packs/{id}"),
        json!({ "name": "My: Pack/2!", "author": "Me", "public": true }),
    )
    .expect(200);
    let anyone = s.client();
    let f = anyone.get(&format!("/v1/packs/{id}/files/logged_on.wav"));
    f.expect(200);
    assert_eq!(f.header("content-type"), "audio/wav");
    assert_eq!(f.header("cache-control"), "private, max-age=3600");
    assert_eq!(f.bytes, wav(0));
    assert_eq!(
        anyone
            .get(&format!("/v1/packs/{id}/files/logged_off.mp3"))
            .header("content-type"),
        "audio/mpeg"
    );
    anyone
        .get(&format!("/v1/packs/{id}/files/newuser.wav"))
        .expect_error(404, "That pack has no such sound");
    let z = anyone.get(&format!("/v1/packs/{id}/pack.zip"));
    z.expect(200);
    assert_eq!(z.header("content-type"), "application/zip");
    assert_eq!(z.header("content-disposition"), "attachment; filename=\"My Pack2.zip\"");
    let mut zip = zip::ZipArchive::new(std::io::Cursor::new(z.bytes.clone())).unwrap();
    let mut names: Vec<String> = (0..zip.len())
        .map(|i| zip.by_index(i).unwrap().name().to_owned())
        .collect();
    names.sort();
    assert_eq!(names, ["logged_off.mp3", "logged_on.wav"]);
    // A bad token is the same as none.
    s.client_with("garbage")
        .get(&format!("/v1/packs/{id}/pack.zip"))
        .expect(200);
    // A name with nothing left: "Sound Pack".
    c.patch(&format!("/v1/packs/{id}"), json!({ "name": "!!!" }))
        .expect(200);
    assert_eq!(
        anyone
            .get(&format!("/v1/packs/{id}/pack.zip"))
            .header("content-disposition"),
        "attachment; filename=\"Sound Pack.zip\""
    );
}

#[test]
fn installs_count_once_per_network_and_pack_each_hour() {
    let mut s = Service::start();
    let (c, _) = signed_in(&s, "inst@example.com");
    let id = pack_with_sound(&c, "a");
    // Private packs aren't counted.
    s.client()
        .post_empty(&format!("/v1/catalog/{id}/installed"))
        .expect(204);
    publish(&c, &id).expect(200);
    let a = s.client().from_address("10.5.0.1");
    for _ in 0..3 {
        a.post_empty(&format!("/v1/catalog/{id}/installed")).expect(204);
    }
    s.client()
        .from_address("10.5.0.2")
        .post_empty(&format!("/v1/catalog/{id}/installed"))
        .expect(204);
    assert_eq!(c.get("/v1/packs")["packs"][0]["installs"], 2);
    // Unknown packs: still 204.
    s.client().post_empty("/v1/catalog/nope/installed").expect(204);
    // Remembered in memory only.
    s.restart();
    a.post_empty(&format!("/v1/catalog/{id}/installed")).expect(204);
    assert_eq!(c.get("/v1/packs")["packs"][0]["installs"], 3);
}

#[test]
fn reports_need_a_published_pack_and_replace_each_other() {
    let s = Service::start();
    let (owner, _) = signed_in(&s, "own@example.com");
    let (reporter, _) = signed_in(&s, "rep@example.com");
    let id = pack_with_sound(&owner, "a");
    reporter
        .post(&format!("/v1/catalog/{id}/report"), json!({ "reason": "x" }))
        .expect_error(404, "There's no published pack like that");
    publish(&owner, &id).expect(200);
    if testing_old() {
        s.client()
            .post(&format!("/v1/catalog/{id}/report"), json!({ "reason": "x" }))
            .expect(401);
    } else {
        // Anyone can report (Apple wants that), signed in or not.
        s.client()
            .post(
                &format!("/v1/catalog/{id}/report"),
                json!({ "reason": "Not signed in" }),
            )
            .expect(204);
    }
    reporter
        .post(&format!("/v1/catalog/{id}/report"), json!({ "reason": "First reason" }))
        .expect(204);
    reporter
        .post(
            &format!("/v1/catalog/{id}/report"),
            json!({ "reason": format!("Second {}", "r".repeat(2000)) }),
        )
        .expect(204);
    let reports: Vec<String> = {
        let db = s.db();
        let mut st = db.prepare("SELECT reason FROM pack_reports").unwrap();
        st.query_map([], |r| r.get(0)).unwrap().map(Result::unwrap).collect()
    };
    assert_eq!(reports.len(), 1, "one report per account and pack");
    assert!(reports[0].starts_with("Second") && reports[0].chars().count() == 1000);
    let (_, out) = s.command(&["pack", "reports"]);
    assert!(out.contains(&id), "{out}");
    if !testing_old() {
        assert!(out.contains("someone not signed in: Not signed in"), "{out}");
    }
}

/// Reports from one address: at most ten an hour, and someone not signed
/// in replaces their own earlier report like an account does.
#[test]
fn reports_without_an_account_are_limited() {
    if testing_old() {
        return;
    }
    let s = Service::start();
    let (owner, _) = signed_in(&s, "lim@example.com");
    let id = pack_with_sound(&owner, "a");
    publish(&owner, &id).expect(200);
    let c = s.client();
    for i in 0..10 {
        c.post(
            &format!("/v1/catalog/{id}/report"),
            json!({ "reason": format!("r{i}") }),
        )
        .expect(204);
    }
    c.post(&format!("/v1/catalog/{id}/report"), json!({ "reason": "again" }))
        .expect_error(409, "Too many reports from here. Try again in an hour.");
    let n: i64 = s
        .db()
        .query_row("SELECT COUNT(*) FROM pack_reports_open", [], |r| r.get(0))
        .unwrap();
    assert_eq!(n, 1, "one per address and pack");
    c.post("/v1/catalog/nope/report", json!({ "reason": "x" })).expect(409);
    // Deleting the pack deletes its reports.
    let (ok, out) = s.command(&["pack", "delete", &id]);
    assert!(ok, "{out}");
    let n: i64 = s
        .db()
        .query_row("SELECT COUNT(*) FROM pack_reports_open", [], |r| r.get(0))
        .unwrap();
    assert_eq!(n, 0);
}

#[test]
fn deleting_packs_and_unused_files() {
    let s = Service::start();
    let (c, _) = signed_in(&s, "gc@example.com");
    let a = pack_with_sound(&c, "a");
    let b = pack_with_sound(&c, "b");
    use sha2::Digest;
    let h = hex::encode(sha2::Sha256::digest(wav(0)));
    let blob = s.path(format!("packs/{}/{}", &h[..2], h));
    assert!(blob.exists());
    c.delete(&format!("/v1/packs/{a}")).expect(204);
    assert!(blob.exists(), "still used by the other pack");
    c.delete(&format!("/v1/packs/{b}/files/logged_on.wav")).expect(200);
    assert!(!blob.exists(), "nothing uses it any more");
    c.delete(&format!("/v1/packs/{a}"))
        .expect_error(404, "You have no sound pack like that");
}

#[test]
fn deleting_an_account_keeps_its_published_packs() {
    let s = Service::start();
    let (c, _) = signed_in(&s, "leaving@example.com");
    let public = pack_with_sound(&c, "a");
    publish(&c, &public).expect(200);
    let private = pack_with_sound(&c, "b");
    upload(&c, &private, "logged_off.mp3", mp3()).expect(200);
    c.post("/v1/account/delete", json!({ "password": "a good password" }))
        .expect(204);
    s.client().get(&format!("/v1/packs/{public}/pack.zip")).expect(200);
    let left: i64 = s
        .db()
        .query_row("SELECT COUNT(*) FROM packs WHERE id = ?1", [&private], |r| r.get(0))
        .unwrap();
    assert_eq!(left, 0);
    let owner: Option<i64> = s
        .db()
        .query_row("SELECT owner FROM packs WHERE id = ?1", [&public], |r| r.get(0))
        .unwrap();
    assert_eq!(owner, None);
    use sha2::Digest;
    let h = hex::encode(sha2::Sha256::digest(mp3()));
    assert!(
        !s.path(format!("packs/{}/{}", &h[..2], h)).exists(),
        "the private pack's own file is cleared"
    );
}

#[test]
fn pack_changes_tell_the_accounts_other_installs() {
    // Through the hosted Monitor's WebSocket, which ended.
    let s = Service::start();
    let (a, _) = signed_in(&s, "tell@example.com");
    let b = conformance::account::sign_in(&s, "tell@example.com", "a good password", "install-2");
    let mut b_ws = s.client_with(b["token"].as_str().unwrap()).websocket("");
    b_ws.until(5, "ready", |m| m["type"] == "ready");
    let id = pack_with_sound(&a, "p");
    let m = b_ws.until(5, "a sync notice", |m| m["type"] == "sync");
    assert_eq!(m["rev"], 0, "pack changes say rev 0");
    publish(&a, &id).expect(200);
    b_ws.until(5, "another notice", |m| m["type"] == "sync");
}

#[test]
fn administrators_assign_and_import_packs() {
    let s = Service::start();
    let (c, _) = signed_in(&s, "adopt@example.com");
    let (other, _) = signed_in(&s, "first@example.com");
    let id = pack_with_sound(&other, "a");
    let (ok, out) = s.command(&["pack", "assign", &id, "adopt@example.com"]);
    assert!(ok, "{out}");
    assert_eq!(c.get("/v1/packs")["packs"][0]["id"], id.as_str());
    let (ok, _) = s.command(&["pack", "assign", &id, "nobody@example.com"]);
    assert!(!ok);
    let (ok, _) = s.command(&["pack", "assign", "missing", "adopt@example.com"]);
    assert!(!ok);
    // An Official pack from a zip: sounds it knows, by contents.
    let zip_path = s.path("official.zip");
    {
        let f = std::fs::File::create(&zip_path).unwrap();
        let mut z = zip::ZipWriter::new(f);
        let opts = zip::write::SimpleFileOptions::default();
        for (name, data) in [
            ("Pack/logged_on.wav", wav(0)),
            ("Pack/not_a_sound.wav", wav(0)),
            ("Pack/user_msg.mp3", wav(0)),
            ("readme.txt", b"hi".to_vec()),
        ] {
            z.start_file(name, opts).unwrap();
            std::io::Write::write_all(&mut z, &data).unwrap();
        }
        z.finish().unwrap();
    }
    let (ok, out) = s.command(&[
        "pack",
        "import-official",
        "official-1",
        "Official",
        "BearWare",
        "3",
        zip_path.to_str().unwrap(),
    ]);
    assert!(ok, "{out}");
    let cat = s.client().get("/v1/catalog");
    let p = cat["packs"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == "official-1")
        .unwrap()
        .clone();
    assert_eq!(
        (p["official"].as_bool(), p["version"].as_str(), p["name"].as_str()),
        (Some(true), Some("3"), Some("Official"))
    );
    let names: Vec<&str> = p["files"]
        .as_array()
        .unwrap()
        .iter()
        .map(|f| f["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, ["logged_on.wav"], "only real sounds with sound names");
}

/// Pack IDs are random and can start with "-": the administrator's commands
/// still take them (the old binary read them as options).
#[test]
fn commands_take_ids_starting_with_a_dash() {
    if testing_old() {
        return;
    }
    let s = Service::start();
    let (c, _) = signed_in(&s, "dash@example.com");
    let id = pack_with_sound(&c, "a");
    publish(&c, &id).expect(200);
    let dashed = format!("-{}", &id[1..]);
    {
        let db = s.db();
        db.execute(
            "UPDATE pack_files SET pack = ?1 WHERE pack = ?2",
            rusqlite::params![dashed, id],
        )
        .unwrap();
        db.execute("UPDATE packs SET id = ?1 WHERE id = ?2", rusqlite::params![dashed, id])
            .unwrap();
    }
    for args in [
        vec!["pack", "hide", &dashed],
        vec!["pack", "show", &dashed],
        vec!["pack", "official", &dashed],
        vec!["pack", "official", &dashed, "--off"],
        vec!["pack", "delete", &dashed],
    ] {
        let (ok, out) = s.command(&args);
        assert!(ok, "{args:?}: {out}");
    }
    assert_eq!(c.get("/v1/packs")["packs"], json!([]), "deleted");
}
