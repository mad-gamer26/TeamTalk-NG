//! The NG service's core, shared by the main service (`ng-service`) and
//! the self-hosted Monitor (`ng-monitor`): storage, NG Account, sync,
//! sound packs, push notifications and the Monitor engine (the hub).

pub mod accounts;
pub mod config;
pub mod home_store;
pub mod hub;
pub mod mail;
pub mod packs;
pub mod push;
pub mod relay_store;
pub mod store;
pub mod sync;
pub mod zip;
