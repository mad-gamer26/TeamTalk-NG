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
