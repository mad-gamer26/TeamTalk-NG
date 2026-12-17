//! A self-hosted Monitor's own records: the phones paired with it (their
//! public keys) and the pairing codes it's showing. The main service has
//! these tables too but never uses them.

use rusqlite::{OptionalExtension, params};
use serde::Serialize;

use crate::store::{Store, now_ms};

#[derive(Debug, Clone, Serialize, PartialEq)]
pub struct Phone {
    /// Its public key (base64).
    pub key: String,
    pub name: String,
    pub paired: i64,
    pub last_seen: i64,
}

#[derive(Debug, Clone)]
pub struct PendingCode {
    pub id: String,
    pub secret: String,
    pub expires: i64,
    pub attempts: i64,
}

/// Wrong tries before a code stops working.
pub const CODE_ATTEMPTS: i64 = 3;

impl Store {
    pub(crate) fn setup_home(&self) -> anyhow::Result<()> {
        self.db.execute_batch(
            "CREATE TABLE IF NOT EXISTS home_phones (
                key TEXT PRIMARY KEY,
                name TEXT NOT NULL,
                paired INTEGER NOT NULL,
                last_seen INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS home_codes (
                id TEXT PRIMARY KEY,
                secret TEXT NOT NULL,
                expires INTEGER NOT NULL,
                attempts INTEGER NOT NULL DEFAULT 0
            );",
        )?;
        Ok(())
    }

    pub fn home_phones(&self) -> anyhow::Result<Vec<Phone>> {
        let mut st = self
            .db
            .prepare("SELECT key, name, paired, last_seen FROM home_phones ORDER BY paired")?;
        let rows = st.query_map([], |r| {
            Ok(Phone {
                key: r.get(0)?,
                name: r.get(1)?,
                paired: r.get(2)?,
                last_seen: r.get(3)?,
            })
        })?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    pub fn is_paired(&self, key: &str) -> anyhow::Result<bool> {
        Ok(self
            .db
            .query_row("SELECT 1 FROM home_phones WHERE key = ?1", [key], |_| Ok(()))
            .optional()?
            .is_some())
    }

    pub fn add_phone(&self, key: &str, name: &str) -> anyhow::Result<()> {
        let now = now_ms();
        self.db.execute(
            "INSERT INTO home_phones (key, name, paired, last_seen) VALUES (?1, ?2, ?3, ?3)
             ON CONFLICT(key) DO UPDATE SET name = ?2, last_seen = ?3",
            params![key, name, now],
        )?;
        Ok(())
    }

    pub fn touch_phone(&self, key: &str) -> anyhow::Result<()> {
        self.db.execute(
            "UPDATE home_phones SET last_seen = ?2 WHERE key = ?1",
            params![key, now_ms()],
        )?;
        Ok(())
    }

    pub fn remove_phone(&self, key: &str) -> anyhow::Result<bool> {
        Ok(self.db.execute("DELETE FROM home_phones WHERE key = ?1", [key])? > 0)
    }

    /// A code to show; any other is ended (one at a time).
    pub fn put_pairing_code(&self, id: &str, secret: &str, expires: i64) -> anyhow::Result<()> {
        self.db.execute("DELETE FROM home_codes", [])?;
        self.db.execute(
            "INSERT INTO home_codes (id, secret, expires) VALUES (?1, ?2, ?3)",
            params![id, secret, expires],
        )?;
        Ok(())
    }

    /// The code with this ID, if it still works.
    pub fn live_pairing_code(&self, id: &str) -> anyhow::Result<Option<PendingCode>> {
        self.db.execute(
            "DELETE FROM home_codes WHERE expires < ?1 OR attempts >= ?2",
            params![now_ms(), CODE_ATTEMPTS],
        )?;
        Ok(self
            .db
            .query_row(
                "SELECT id, secret, expires, attempts FROM home_codes WHERE id = ?1",
                [id],
                |r| {
                    Ok(PendingCode {
                        id: r.get(0)?,
                        secret: r.get(1)?,
                        expires: r.get(2)?,
                        attempts: r.get(3)?,
                    })
                },
            )
            .optional()?)
    }

    pub fn pairing_code_failed(&self, id: &str) -> anyhow::Result<()> {
        self.db
            .execute("UPDATE home_codes SET attempts = attempts + 1 WHERE id = ?1", [id])?;
        Ok(())
    }

    pub fn pairing_code_used(&self, id: &str) -> anyhow::Result<()> {
        self.db.execute("DELETE FROM home_codes WHERE id = ?1", [id])?;
        Ok(())
    }
}
