//! The HTTP API: the `/v1` API ngmon had (the Monitor and NG Account), and
//! the relay for self-hosted Monitors. The main service serves all of it;
//! a self-hosted Monitor serves the Monitor part through its tunnel.

pub mod account_api;
pub mod api;
pub mod relay;

// The core's modules under the names the API code uses (crate::hub, …).
pub use ng_core::{accounts, hub, packs, push, store, sync};
pub use ng_tt as tt;
