# The NG service and your own Monitor

The server side of TeamTalk NG, in Rust. It needs no TeamTalk SDK: `ng-tt`
speaks the TeamTalk 5 client protocol itself, so the Monitor builds for
every platform.

| Crate | What it is |
| --- | --- |
| `crates/ng-service` | The NG service at ttmonitor.mad-gamer.com: the push gateway (APNs and FCM), the hosted Monitor, NG Account (for publishing sound packs) and the static sound pack catalog, and the relay to self-hosted Monitors |
| `crates/ng-monitor` | `ng-monitor`, the Monitor you run yourself on Windows, Mac or Linux: it stays logged in to your servers and sends your notifications sealed through the relay, so the NG service never sees your passwords or messages |
| `crates/ng-api` | The HTTP and WebSocket API both of them serve |
| `crates/ng-core` | Monitoring, storage, pushes and configuration |
| `crates/ng-tt` | The TeamTalk 5 client protocol in pure Rust |
| `../crates/ng-relay` | Pairing codes (SPAKE2) and end-to-end sessions (Noise), shared with the app |
| `conformance` | A black-box test suite of the service's whole API, run against real TeamTalk servers |

How it fits together: [docs/design.md](docs/design.md); the API: [docs/spec.md](docs/spec.md).

## Running your own Monitor

Linux or Mac: `curl -fsSL https://ttmonitor.mad-gamer.com/install.sh | sh`.
Windows (PowerShell): `irm https://ttmonitor.mad-gamer.com/install.ps1 | iex`.
Then `ng-monitor setup` (it shows a pairing code; `ng-monitor pair` makes
another for each phone) and enter the code in TeamTalk NG under
Settings → Monitor → Use my own Monitor. The installers
download a `monitor-v*` release from this repository and check its SHA-256.

## Building and testing

```sh
cd server
cargo build                       # ng-service and ng-monitor
cargo test --workspace --exclude conformance
```

The conformance suite (`cargo test -p conformance`) logs real TeamTalk
people in through the app's core, so it needs BearWare's SDK (`scripts/fetch-sdk.sh
linux` at the repository's root, or `TTNG_SDK_DIR`); its `tt5srv` is the
TeamTalk server the tests run.

Running the service: `ng-service --config ngmon.toml serve`; every setting,
with its default, is described in `crates/ng-core/src/config.rs`.
Releases of the Monitor: `scripts/package-monitor.sh`.
