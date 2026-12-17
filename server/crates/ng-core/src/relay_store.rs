//! Self-hosted Monitors known to the relay: an ID people's phones use to
//! reach it, and the hash of its secret token. Nothing else about them (no
//! servers, no credentials, no messages) is kept here.

use rusqlite::{OptionalExtension, params};
use serde::Serialize;

use crate::store::{Store, now_ms};

#[derive(Debug, Clone, Serialize)]
pub struct RelayMonitor {
    pub id: String,
    pub name: String,
    pub created: i64,
    pub last_seen: i64,
}

impl Store {
    pub(crate) fn setup_relay(&self) -> anyhow::Result<()> {
        self.db.execute_batch(
            "CREATE TABLE IF NOT EXISTS relay_monitors (
                id TEXT PRIMARY KEY,
                token_hash TEXT NOT NULL UNIQUE,
                name TEXT NOT NULL,
                created INTEGER NOT NULL,
                last_seen INTEGER NOT NULL
            );",
        )?;
        Ok(())
    }

    pub fn add_relay_monitor(&self, id: &str, token_hash: &str, name: &str) -> anyhow::Result<()> {
        let now = now_ms();
        self.db.execute(
            "INSERT INTO relay_monitors (id, token_hash, name, created, last_seen) VALUES (?1, ?2, ?3, ?4, ?4)",
            params![id, token_hash, name, now],
        )?;
        Ok(())
    }

    pub fn relay_monitor_by_token(&self, token_hash: &str) -> anyhow::Result<Option<RelayMonitor>> {
        Ok(self
            .db
            .query_row(
                "SELECT id, name, created, last_seen FROM relay_monitors WHERE token_hash = ?1",
                [token_hash],
                |r| {
                    Ok(RelayMonitor {
                        id: r.get(0)?,
                        name: r.get(1)?,
                        created: r.get(2)?,
                        last_seen: r.get(3)?,
                    })
                },
            )
            .optional()?)
    }

    pub fn relay_monitor(&self, id: &str) -> anyhow::Result<Option<RelayMonitor>> {
        Ok(self
            .db
            .query_row(
                "SELECT id, name, created, last_seen FROM relay_monitors WHERE id = ?1",
                [id],
                |r| {
                    Ok(RelayMonitor {
                        id: r.get(0)?,
                        name: r.get(1)?,
                        created: r.get(2)?,
                        last_seen: r.get(3)?,
                    })
                },
            )
            .optional()?)
    }

    pub fn touch_relay_monitor(&self, id: &str) -> anyhow::Result<()> {
        self.db.execute(
            "UPDATE relay_monitors SET last_seen = ?2 WHERE id = ?1",
            params![id, now_ms()],
        )?;
        Ok(())
    }

    pub fn relay_monitors(&self) -> anyhow::Result<Vec<RelayMonitor>> {
        let mut st = self
            .db
            .prepare("SELECT id, name, created, last_seen FROM relay_monitors ORDER BY created")?;
        let rows = st.query_map([], |r| {
            Ok(RelayMonitor {
                id: r.get(0)?,
                name: r.get(1)?,
                created: r.get(2)?,
                last_seen: r.get(3)?,
            })
        })?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    pub fn remove_relay_monitor(&self, id: &str) -> anyhow::Result<bool> {
        Ok(self.db.execute("DELETE FROM relay_monitors WHERE id = ?1", [id])? > 0)
    }
}
