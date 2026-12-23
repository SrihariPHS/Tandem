//! Tandem's host: everything a computer does so that its owner can reach it.

mod awake;
pub mod input;
pub mod pairing;
pub mod screen;
pub mod server;
pub mod session;
pub mod store;
pub mod tailnet;
pub mod terminal;

use anyhow::Result;
use parking_lot::Mutex;
use std::{path::Path, sync::Arc};
use tokio::sync::watch;

pub struct Host {
    pub store: store::Store,
    pub pairing: pairing::Pairing,
    pub terminals: Arc<terminal::Terminals>,
    pub tailnet: server::Tailnet,
    sessions: Mutex<Vec<Arc<session::Session>>>,
    version: watch::Sender<u64>,
}

impl Host {
    pub fn open(dir: &Path) -> Result<Arc<Self>> {
        Ok(Arc::new(Self {
            store: store::Store::open(dir)?,
            pairing: Default::default(),
            terminals: Default::default(),
            tailnet: Default::default(),
            sessions: Default::default(),
            version: watch::channel(1).0,
        }))
    }

    /// Wakes everything that depends on access, sessions or requests.
    pub fn touch(&self) {
        self.version.send_modify(|v| *v += 1);
    }

    pub fn changes(&self) -> watch::Receiver<u64> {
        self.version.subscribe()
    }

    pub fn sessions(&self) -> Vec<session::SessionInfo> {
        self.sessions.lock().iter().map(|s| s.info.lock().clone()).collect()
    }

    fn add_session(&self, s: Arc<session::Session>) {
        self.sessions.lock().push(s);
        self.touch();
    }

    fn remove_session(&self, s: &Arc<session::Session>) {
        self.sessions.lock().retain(|o| !Arc::ptr_eq(o, s));
        self.touch();
    }

    /// Ends one session, or all of them.
    pub fn disconnect(&self, id: Option<&str>) {
        for s in self.sessions.lock().iter() {
            if id.is_none_or(|id| s.info.lock().id == id) {
                s.stop.cancel();
            }
        }
    }

    pub fn revoke(&self, grant: &str) -> Result<bool> {
        let removed = self.store.revoke(grant)?;
        self.terminals.kill_all(grant);
        self.touch();
        Ok(removed)
    }

    pub fn set_enabled(&self, on: bool) -> Result<()> {
        self.store.set_enabled(on)?;
        if !on {
            self.pairing.clear();
        }
        self.touch();
        Ok(())
    }
}

/// Where Tandem keeps its settings for this user.
pub fn data_dir() -> std::path::PathBuf {
    if let Some(dir) = std::env::var_os("TANDEM_DATA_DIR") {
        return dir.into();
    }
    let home = std::env::home_dir().unwrap_or_default();
    // "tandem" belongs to the previous version, which may still be running.
    if cfg!(target_os = "macos") {
        home.join("Library/Application Support/Tandem 2")
    } else if cfg!(windows) {
        std::env::var_os("LOCALAPPDATA").map(Into::into).unwrap_or(home).join("Tandem 2")
    } else {
        std::env::var_os("XDG_CONFIG_HOME").map(Into::into).unwrap_or(home.join(".config")).join("tandem-2")
    }
}
