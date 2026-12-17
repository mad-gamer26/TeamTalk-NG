//! The central service as it is now (new binary only): what ended (the
//! hosted Monitor and server sync, said plainly), and the public sound pack
//! catalog as static files for ttng-soundpacks.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use conformance::account::signed_in;
use conformance::*;

fn wav(extra: usize) -> Vec<u8> {
    let mut v = b"RIFF\0\0\0\0WAVEfmt ".to_vec();
    v.extend(std::iter::repeat_n(0u8, 32 + extra));
    v
}

#[test]
fn sync_is_gone_said_plainly_and_the_hosted_monitor_stays() {
    if testing_old() {
        return;
    }
    let s = Service::start();
    let c = s.client();
    for method in ["GET", "POST"] {
        let r = c.raw(method, "/v1/sync", b"{}".to_vec(), "application/json");
        assert_eq!(r.status, 410);
        assert!(r["error"].as_str().unwrap().contains("iCloud"), "{}", r.json);
    }
    let (signed, _) = signed_in(&s, "gone@example.com");
    signed.post("/v1/account/release-monitors", json!({})).expect(404);
    // The hosted Monitor is still offered: an install registers on its own.
    let r = c.post("/v1/register", json!({ "device_name": "Phone" }));
    r.expect(200);
    let t = r["token"].as_str().unwrap().to_owned();
    assert_eq!(c.with_token(&t).get("/v1/servers")["servers"], json!([]));
    // What else stays: the service, accounts and the catalog.
    assert_eq!(c.get("/v1/info")["api"], 1);
    signed.get("/v1/account").expect(200);
    c.get("/v1/catalog").expect(200);
}

fn catalog_dir() -> PathBuf {
    std::env::temp_dir().join(format!("ng-catalog-{}-{}", std::process::id(), rand::random::<u64>()))
}

/// packs.json once it says `ok` (the service writes it every few seconds).
fn wait_json(dir: &Path, what: &str, ok: impl Fn(&Value) -> bool) -> Value {
    let end = Instant::now() + Duration::from_secs(15);
    loop {
        if let Some(v) = std::fs::read(dir.join("packs.json"))
            .ok()
            .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            && ok(&v)
        {
            return v;
        }
        assert!(Instant::now() < end, "packs.json never had {what}");
        std::thread::sleep(Duration::from_millis(200));
    }
}

fn zips(dir: &Path) -> Vec<String> {
    let mut v: Vec<String> = std::fs::read_dir(dir.join("packs"))
        .map(|d| {
            d.flatten()
                .map(|e| e.file_name().to_string_lossy().into_owned())
                .collect()
        })
        .unwrap_or_default();
    v.sort();
    v
}

#[test]
fn the_catalog_is_written_as_static_files() {
    if testing_old() {
        return;
    }
    let dir = catalog_dir();
    let s = Service::with(Options {
        top: format!(
            "[catalog]\ndir = \"{}\"\nurl = \"https://packs.example.com/\"",
            dir.display()
        ),
        ..Options::default()
    });
    // Empty at first: the old app's format, no packs.
    let v = wait_json(&dir, "an empty catalog", |v| v["packs"] == json!([]));
    assert_eq!(v, json!({ "packs": [] }));

    // A pack published: listed at once (no review), with its zip.
    let (c, _) = signed_in(&s, "maker@example.com");
    let p = c.post("/v1/packs", json!({ "local_id": "l1", "name": "Mine" }));
    let id = p["id"].as_str().unwrap().to_owned();
    c.raw(
        "PUT",
        &format!("/v1/packs/{id}/files/logged_on.wav"),
        wav(10),
        "application/octet-stream",
    )
    .expect(200);
    let pub1 = c.patch(
        &format!("/v1/packs/{id}"),
        json!({ "name": "Bright", "author": "Maker", "description": "Short and bright", "public": true }),
    );
    pub1.expect(200);
    let version = pub1["version"].as_str().unwrap().to_owned();
    assert_eq!(version, "1");
    let v = wait_json(&dir, "the published pack", |v| {
        v["packs"].as_array().is_some_and(|a| a.len() == 1)
    });
    let entry = &v["packs"][0];
    assert_eq!(entry["id"], id.as_str());
    assert_eq!(
        (
            entry["name"].as_str(),
            entry["author"].as_str(),
            entry["description"].as_str()
        ),
        (Some("Bright"), Some("Maker"), Some("Short and bright"))
    );
    assert_eq!(entry["version"], version.as_str(), "a string, as the old app reads it");
    let url = entry["download_url"].as_str().unwrap().to_owned();
    let file = url.rsplit('/').next().unwrap().to_owned();
    assert_eq!(
        url,
        format!("https://packs.example.com/packs/{file}"),
        "no double slash"
    );
    assert!(file.starts_with(&format!("{id}-")) && file.ends_with(".zip"), "{file}");
    assert_eq!(zips(&dir), vec![file.clone()]);
    // The zip is the pack's: the same bytes as the service's own download,
    // with its checksum and size (for the new app to check).
    let served = s.client().get(&format!("/v1/packs/{id}/pack.zip"));
    let bytes = std::fs::read(dir.join("packs").join(&file)).unwrap();
    assert_eq!(bytes, served.bytes);
    use sha2::Digest;
    let sum: String = sha2::Sha256::digest(&bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect();
    assert_eq!(entry["sha256"], sum.as_str());
    assert_eq!(entry["size"], bytes.len());
    assert_eq!(entry["official"], false);
    // Who published it: an opaque name, the same for all the account's
    // packs, nothing like its account number or email.
    let publisher = entry["publisher"].as_str().unwrap().to_owned();
    assert_eq!(publisher.len(), 16, "{publisher}");
    assert!(!publisher.contains("maker"), "{publisher}");
    let p2 = c.post("/v1/packs", json!({ "local_id": "l2", "name": "Second" }));
    let id2 = p2["id"].as_str().unwrap().to_owned();
    c.raw(
        "PUT",
        &format!("/v1/packs/{id2}/files/logged_on.wav"),
        wav(11),
        "application/octet-stream",
    )
    .expect(200);
    c.patch(
        &format!("/v1/packs/{id2}"),
        json!({ "author": "Maker", "public": true }),
    )
    .expect(200);
    let v2 = wait_json(&dir, "both packs", |v| {
        v["packs"].as_array().is_some_and(|a| a.len() == 2)
    });
    assert!(
        v2["packs"]
            .as_array()
            .unwrap()
            .iter()
            .all(|p| p["publisher"] == publisher.as_str()),
        "one publisher: {v2}"
    );
    let (other, _) = signed_in(&s, "someone@example.com");
    let p3 = other.post("/v1/packs", json!({ "local_id": "l3", "name": "Theirs" }));
    let id3 = p3["id"].as_str().unwrap().to_owned();
    other
        .raw(
            "PUT",
            &format!("/v1/packs/{id3}/files/logged_on.wav"),
            wav(12),
            "application/octet-stream",
        )
        .expect(200);
    other
        .patch(
            &format!("/v1/packs/{id3}"),
            json!({ "author": "Other", "public": true }),
        )
        .expect(200);
    let v3 = wait_json(&dir, "three packs", |v| {
        v["packs"].as_array().is_some_and(|a| a.len() == 3)
    });
    let theirs = v3["packs"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == id3.as_str())
        .unwrap();
    assert_ne!(theirs["publisher"], publisher.as_str(), "another account, another name");
    for gone in [&id2, &id3] {
        let c = if gone == &id2 { &c } else { &other };
        c.delete(&format!("/v1/packs/{gone}")).expect(204);
    }
    wait_json(&dir, "back to one", |v| {
        v["packs"].as_array().is_some_and(|a| a.len() == 1)
    });
    // Readable by the web server.
    use std::os::unix::fs::PermissionsExt;
    assert_eq!(
        std::fs::metadata(dir.join("packs.json")).unwrap().permissions().mode() & 0o777,
        0o644
    );
    assert_eq!(
        std::fs::metadata(dir.join("packs").join(&file))
            .unwrap()
            .permissions()
            .mode()
            & 0o777,
        0o644
    );
    assert_eq!(
        std::fs::metadata(dir.join("packs")).unwrap().permissions().mode() & 0o777,
        0o755,
        "the folder too"
    );

    // New sounds: a new address (whatever the version says); the old zip goes.
    c.raw(
        "PUT",
        &format!("/v1/packs/{id}/files/logged_off.wav"),
        wav(20),
        "application/octet-stream",
    )
    .expect(200);
    let v = wait_json(&dir, "the new sounds", |v| {
        v["packs"][0]["download_url"] != url.as_str()
    });
    let new_file = v["packs"][0]["download_url"]
        .as_str()
        .unwrap()
        .rsplit('/')
        .next()
        .unwrap()
        .to_owned();
    let end = Instant::now() + Duration::from_secs(10);
    while zips(&dir) != vec![new_file.clone()] {
        assert!(Instant::now() < end, "zips: {:?}", zips(&dir));
        std::thread::sleep(Duration::from_millis(200));
    }
    let served = s.client().get(&format!("/v1/packs/{id}/pack.zip"));
    assert_eq!(
        std::fs::read(dir.join("packs").join(&new_file)).unwrap(),
        served.bytes,
        "the new sounds in it"
    );

    // Withdrawn: gone from the catalog and its zip removed.
    c.patch(&format!("/v1/packs/{id}"), json!({ "public": false }))
        .expect(200);
    wait_json(&dir, "the pack withdrawn", |v| v["packs"] == json!([]));
    let end = Instant::now() + Duration::from_secs(10);
    while !zips(&dir).is_empty() {
        assert!(Instant::now() < end, "zips left: {:?}", zips(&dir));
        std::thread::sleep(Duration::from_millis(200));
    }
    std::fs::remove_dir_all(&dir).ok();
}
