//! The TeamTalk 5 client protocol, in pure Rust (no BearWare SDK), so the
//! Monitor builds and runs on every platform a home Monitor does:
//! - [`line`]: the text protocol's lines (`name key=value …`);
//! - [`state`]: a server as one client sees it, and the events it yields;
//! - [`conn`]: a logged-in session that keeps itself connected.

pub mod conn;
pub mod line;
pub mod state;
