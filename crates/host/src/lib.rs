//! Tandem's host: everything a computer does so that its owner can reach it.

mod awake;
mod clipboard;
pub mod input;
pub mod links;
pub mod pairing;
#[cfg(target_os = "android")]
pub mod phone;
pub mod screen;
pub mod server;
pub mod session;
pub mod store;
pub mod tailnet;
pub mod terminal;

use anyhow::Result;
use parking_lot::Mutex;
use std::{
    net::IpAddr,
    path::Path,
    sync::{Arc, OnceLock},
};
use tokio::sync::watch;

/// What only an installed app can do on the host's behalf.
pub trait Shell: Send + Sync {
    fn opens_at_login(&self) -> bool;
    fn open_at_login(&self, on: bool);
}

pub struct Host {
    pub store: store::Store,
    pub pairing: pairing::Pairing,
    pub terminals: Arc<terminal::Terminals>,
    pub tailnet: server::Tailnet,
    sessions: Mutex<Vec<Arc<session::Session>>>,
    version: watch::Sender<u64>,
    shell: OnceLock<Box<dyn Shell>>,
    /// Wakes the task that keeps linked devices in step.
    relink: tokio::sync::Notify,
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
            shell: OnceLock::new(),
            relink: Default::default(),
        }))
    }

    pub fn set_shell(&self, shell: Box<dyn Shell>) {
        let _ = self.shell.set(shell);
    }

    /// `None` when Tandem runs without its app and cannot know.
    pub fn shell(&self) -> Option<&dyn Shell> {
        self.shell.get().map(|s| &**s)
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

    /// Removes a device. With its last entry goes its link, or it could walk
    /// straight back in. One device can have several: an app and a browser.
    pub fn revoke(&self, grant: &str) -> Result<bool> {
        let addr = self.store.grant(grant).and_then(|g| g.addr);
        let removed = self.store.revoke(grant)?;
        self.terminals.kill_all(grant);
        if let Some(addr) = addr.filter(|a| self.linked(*a) && !self.store.grants().iter().any(|g| g.addr == Some(*a))) {
            self.unlink(addr);
        }
        self.touch();
        Ok(removed)
    }

    /// This device's own Tailscale address.
    pub fn address(&self) -> Option<IpAddr> {
        self.tailnet.status()?.ok()?.addrs.first().copied()
    }

    pub fn linked(&self, addr: IpAddr) -> bool {
        Some(addr) != self.address() && self.store.links().iter().any(|l| l.addr == addr && !l.gone)
    }

    pub fn link(&self, mut new: Vec<links::Link>) {
        if let Some(me) = self.address() {
            new.push(links::Link { id: self.store.id(), ..links::Link::new(me, &self.store.name(), std::env::consts::OS) });
        }
        self.merge_links(new);
    }

    pub fn unlink(&self, addr: IpAddr) {
        if let Some(old) = self.store.links().into_iter().find(|l| l.addr == addr) {
            self.merge_links(vec![links::Link { at: store::now(), gone: true, ..old }]);
        }
    }

    fn merge_links(&self, new: Vec<links::Link>) {
        match self.store.merge_links(new, self.address()) {
            Ok(Some(ended)) => {
                for grant in ended {
                    self.terminals.kill_all(&grant);
                }
                self.relink.notify_waiters();
                self.touch();
            }
            Ok(None) => {}
            Err(e) => tracing::error!("could not save the linked devices: {e:#}"),
        }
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
    // Named before this version took over the name. Moving it would risk everyone's
    // pairings, and "tandem" may still hold the previous version's settings.
    if cfg!(target_os = "macos") {
        home.join("Library/Application Support/Tandem 2")
    } else if cfg!(windows) {
        std::env::var_os("LOCALAPPDATA").map(Into::into).unwrap_or(home).join("Tandem 2")
    } else {
        std::env::var_os("XDG_CONFIG_HOME").map(Into::into).unwrap_or(home.join(".config")).join("tandem-2")
    }
}
