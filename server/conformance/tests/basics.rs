//! The service answers: its info, unknown routes, bodies it can't read.

use conformance::*;

#[test]
fn info_says_what_it_is() {
    let s = Service::start();
    let r = s.client().get("/v1/info");
    r.expect(200);
    assert_eq!(r["service"], "ngmon");
    assert_eq!(r["api"], 1);
    assert!(r["version"].is_string(), "{:?}", r.json);
    assert_eq!(r["name"], s.name.as_str(), "the configured client_name");
}

#[test]
fn unknown_routes_and_methods() {
    let s = Service::start();
    assert_eq!(s.client().get("/v1/nothing").status, 404);
    assert_eq!(s.client().delete("/v1/info").status, 405);
}

/// The install scripts for your own Monitor, as plain text (new service only).
#[test]
fn the_install_scripts() {
    if conformance::testing_old() {
        return;
    }
    let s = conformance::Service::start();
    for (path, start) in [("/install.sh", "#!/bin/sh"), ("/install.ps1", "# Installs")] {
        let r = reqwest::blocking::get(format!("{}{path}", s.url)).unwrap();
        assert_eq!(r.status(), 200, "{path}");
        assert_eq!(r.headers()["content-type"], "text/plain; charset=utf-8", "{path}");
        assert_eq!(r.headers()["x-content-type-options"], "nosniff", "{path}");
        let text = r.text().unwrap();
        assert!(text.starts_with(start), "{path}");
        assert!(
            text.contains("mad-gamer26/TeamTalk-NG"),
            "{path}: fetches the program from the releases"
        );
    }
}
