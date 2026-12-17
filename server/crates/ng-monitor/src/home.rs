//! Where a self-hosted Monitor keeps its things, and its settings:
//! - Windows: `%ProgramData%\NG Monitor` (the service and its commands);
//! - macOS: `~/Library/Application Support/NG Monitor`;
//! - Linux: `~/.local/share/ng-monitor`.
//!
//! `NG_MONITOR_HOME` puts it elsewhere (tests, several Monitors on one
//! machine). Files with secrets (`monitor.toml`, `monitor.key`,
//! `secret.key`) are readable only by their owner.

use std::path::{Path, PathBuf};

use anyhow::Context;
use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use serde::{Deserialize, Serialize};

/// The main service whose relay this Monitor uses.
pub const DEFAULT_RELAY: &str = "https://ttmonitor.mad-gamer.com";

pub fn dir() -> PathBuf {
    if let Some(d) = std::env::var_os("NG_MONITOR_HOME") {
        return PathBuf::from(d);
    }
    #[cfg(windows)]
    {
        let base = std::env::var_os("ProgramData")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from(r"C:\ProgramData"));
        base.join("NG Monitor")
    }
    #[cfg(target_os = "macos")]
    {
        dirs::data_dir()
            .unwrap_or_else(|| PathBuf::from("."))
            .join("NG Monitor")
    }
    #[cfg(not(any(windows, target_os = "macos")))]
    {
        dirs::data_dir()
            .unwrap_or_else(|| PathBuf::from("."))
            .join("ng-monitor")
    }
}

/// `monitor.toml`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Settings {
    /// The main service (its relay), such as https://ttmonitor.mad-gamer.com.
    pub relay: String,
    /// What it's called (shown when pairing).
    pub name: String,
    /// Its ID at the relay, and the token proving it.
    pub monitor_id: String,
    pub relay_token: String,
    /// Its own Monitor sign-up's token (the phones' requests use it).
    pub device_token: String,
    pub device_id: i64,
}

pub struct Home {
    pub dir: PathBuf,
}

impl Home {
    pub fn open() -> anyhow::Result<Home> {
        Home::at(dir())
    }

    pub fn at(dir: PathBuf) -> anyhow::Result<Home> {
        std::fs::create_dir_all(dir.join("data")).with_context(|| format!("Could not make {}", dir.display()))?;
        private_dir(&dir);
        Ok(Home { dir })
    }

    pub fn settings_path(&self) -> PathBuf {
        self.dir.join("monitor.toml")
    }

    pub fn settings(&self) -> anyhow::Result<Option<Settings>> {
        match std::fs::read_to_string(self.settings_path()) {
            Ok(t) => Ok(Some(toml::from_str(&t).with_context(|| {
                format!("{} isn't readable", self.settings_path().display())
            })?)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e).context("Could not read the Monitor's settings"),
        }
    }

    pub fn save_settings(&self, s: &Settings) -> anyhow::Result<()> {
        write_private(&self.settings_path(), toml::to_string(s)?.as_bytes())
    }

    /// The Monitor's long-term key (made the first time).
    pub fn keys(&self) -> anyhow::Result<ng_relay::Keys> {
        let path = self.dir.join("monitor.key");
        match std::fs::read_to_string(&path) {
            Ok(t) => {
                let bytes: [u8; 32] = B64
                    .decode(t.trim())?
                    .try_into()
                    .map_err(|_| anyhow::anyhow!("{} isn't a key", path.display()))?;
                Ok(ng_relay::Keys::from_private(bytes))
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                let k = ng_relay::Keys::generate();
                write_private(&path, format!("{}\n", B64.encode(k.private)).as_bytes())?;
                Ok(k)
            }
            Err(e) => Err(e).context("Could not read the Monitor's key"),
        }
    }

    /// The database (the same as the main service's Monitor), with stored
    /// passwords sealed by `secret.key`.
    pub fn store(&self) -> anyhow::Result<ng_core::store::Store> {
        let key_path = self.dir.join("secret.key");
        let key = ng_core::store::secret_key(&key_path)?;
        ng_core::store::Store::open(&self.dir.join("data/monitor.sqlite"), key)
    }

    /// Written by the background Monitor every few seconds.
    pub fn status_path(&self) -> PathBuf {
        self.dir.join("status.json")
    }
}

/// Writes a file only its owner can read (replacing it whole).
pub fn write_private(path: &Path, data: &[u8]) -> anyhow::Result<()> {
    let tmp = path.with_extension("tmp");
    {
        #[cfg(unix)]
        let mut f = {
            use std::os::unix::fs::OpenOptionsExt;
            std::fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(0o600)
                .open(&tmp)
        }
        .with_context(|| format!("Could not write {}", tmp.display()))?;
        #[cfg(not(unix))]
        let mut f = std::fs::File::create(&tmp).with_context(|| format!("Could not write {}", tmp.display()))?;
        std::io::Write::write_all(&mut f, data)?;
        f.sync_all()?;
    }
    std::fs::rename(&tmp, path)?;
    Ok(())
}

/// The folder itself: only its owner (Unix). On Windows, ProgramData's
/// own permissions apply, and the installer restricts the folder.
fn private_dir(_dir: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(_dir, std::fs::Permissions::from_mode(0o700));
    }
}
