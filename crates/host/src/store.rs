//! Who may use this computer, and what they may do.
//!
//! Only a hash of each controller's token is stored. A grant is also tied to the
//! Tailscale node that paired, so a copied token is useless from another machine.

use crate::links::{self, Link};
use anyhow::{Context, Result};
use parking_lot::RwLock;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    net::IpAddr,
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};
use subtle::ConstantTimeEq;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Permissions {
    pub view: bool,
    pub control: bool,
    pub commands: bool,
    pub clipboard: bool,
    pub files: bool,
}

impl Default for Permissions {
    /// Seeing and controlling the screen is what pairing is for. Everything that
    /// reaches further is switched on by the person at the computer.
    fn default() -> Self {
        Self { view: true, control: true, commands: false, clipboard: false, files: false }
    }
}

impl Permissions {
    /// A phone has no terminal to offer and no Downloads folder an app may write
    /// to directly, so nobody can be given either.
    fn possible(self) -> Self {
        if cfg!(target_os = "android") { Self { commands: false, files: false, ..self } } else { self }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Grant {
    pub id: String,
    pub name: String,
    token_hash: String,
    /// Tailscale's stable node ID. `None` only for a loopback pairing.
    pub node: Option<String>,
    /// Where it connects from, so unlinking a device also ends what it was allowed.
    #[serde(default)]
    pub addr: Option<IpAddr>,
    pub permissions: Permissions,
    pub created: u64,
    #[serde(default)]
    pub last_seen: u64,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
struct Data {
    id: String,
    name: String,
    admin_token: String,
    /// The master switch: off means nobody can connect.
    enabled: bool,
    grants: Vec<Grant>,
    links: Vec<Link>,
}

pub struct Store {
    path: PathBuf,
    data: RwLock<Data>,
}

pub fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

pub fn random_hex(bytes: usize) -> String {
    let mut buf = vec![0u8; bytes];
    getrandom::fill(&mut buf).expect("the system random source failed");
    buf.iter().map(|b| format!("{b:02x}")).collect()
}

fn hash(token: &str) -> String {
    Sha256::digest(token.as_bytes()).iter().map(|b| format!("{b:02x}")).collect()
}

pub fn same(a: &str, b: &str) -> bool {
    a.as_bytes().ct_eq(b.as_bytes()).into()
}

impl Store {
    pub fn open(dir: &Path) -> Result<Self> {
        std::fs::create_dir_all(dir).with_context(|| format!("creating {}", dir.display()))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(dir, std::fs::Permissions::from_mode(0o700))?;
        }
        let path = dir.join("tandem.json");
        // A damaged file must stop startup: replacing it would silently drop
        // the owner's decisions about who is allowed in.
        let data = match std::fs::read(&path) {
            Ok(raw) => serde_json::from_slice(&raw)
                .with_context(|| format!("{} is damaged", path.display()))?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Data {
                id: random_hex(8),
                name: default_name(),
                admin_token: random_hex(32),
                enabled: true,
                grants: vec![],
                links: vec![],
            },
            Err(e) => return Err(e.into()),
        };
        let store = Self { path, data: RwLock::new(data) };
        store.save(&store.data.read())?;
        Ok(store)
    }

    fn save(&self, data: &Data) -> Result<()> {
        use std::io::Write;
        let tmp = self.path.with_extension("tmp");
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&tmp)?;
        file.write_all(&serde_json::to_vec_pretty(data)?)?;
        file.sync_all()?;
        std::fs::rename(&tmp, &self.path)?;
        Ok(())
    }

    /// Applies a change and saves it before anyone can observe it, so a failed
    /// write never leaves memory and disk disagreeing about access.
    fn update<T>(&self, change: impl FnOnce(&mut Data) -> T) -> Result<T> {
        let mut guard = self.data.write();
        let mut next = guard.clone();
        let out = change(&mut next);
        self.save(&next)?;
        *guard = next;
        Ok(out)
    }

    pub fn id(&self) -> String {
        self.data.read().id.clone()
    }
    pub fn name(&self) -> String {
        self.data.read().name.clone()
    }
    pub fn set_name(&self, name: &str) -> Result<()> {
        let name = clean_name(name);
        self.update(|d| d.name = name)
    }
    pub fn admin_token(&self) -> String {
        self.data.read().admin_token.clone()
    }
    pub fn enabled(&self) -> bool {
        self.data.read().enabled
    }
    pub fn set_enabled(&self, on: bool) -> Result<()> {
        self.update(|d| d.enabled = on)
    }
    pub fn grants(&self) -> Vec<Grant> {
        self.data.read().grants.clone()
    }
    pub fn grant(&self, id: &str) -> Option<Grant> {
        self.data.read().grants.iter().find(|g| g.id == id).cloned()
    }

    /// Adds a controller and returns its token, which is never stored or shown again.
    pub fn allow(&self, name: &str, node: Option<String>, addr: Option<IpAddr>, permissions: Permissions) -> Result<(Grant, String)> {
        let token = random_hex(32);
        let grant = Grant {
            id: random_hex(8),
            name: clean_name(name),
            token_hash: hash(&token),
            node,
            addr,
            permissions: permissions.possible(),
            created: now(),
            last_seen: now(),
        };
        self.update(|d| d.grants.push(grant.clone()))?;
        Ok((grant, token))
    }

    pub fn verify(&self, token: &str, node: Option<&str>) -> Option<Grant> {
        let hashed = hash(token);
        let grant = self.data.read().grants.iter().find(|g| same(&g.token_hash, &hashed)).cloned()?;
        (grant.node.as_deref() == node).then_some(grant)
    }

    /// Devices allowed by an earlier version have no address saved yet.
    pub fn located(&self, id: &str, addr: IpAddr) {
        let _ = self.update(|d| {
            if let Some(g) = d.grants.iter_mut().find(|g| g.id == id) {
                g.addr = Some(addr);
            }
        });
    }

    pub fn links(&self) -> Vec<Link> {
        self.data.read().links.clone()
    }

    /// `None` when nothing was new, otherwise the grants that ended with it.
    pub fn merge_links(&self, new: Vec<Link>, me: Option<IpAddr>) -> Result<Option<Vec<String>>> {
        let was = self.links();
        let mut next = was.clone();
        if !links::merge(&mut next, new, me) {
            return Ok(None);
        }
        self.update(|d| {
            // Again, in case another device's list arrived in between.
            let had: Vec<IpAddr> = d.links.iter().filter(|l| !l.gone).map(|l| l.addr).collect();
            links::merge(&mut d.links, next, me);
            let lost: Vec<IpAddr> = had.into_iter().filter(|a| !d.links.iter().any(|l| l.addr == *a && !l.gone)).collect();
            let (ended, kept) = std::mem::take(&mut d.grants).into_iter().partition(|g: &Grant| g.addr.is_some_and(|a| lost.contains(&a)));
            d.grants = kept;
            Some(ended.into_iter().map(|g| g.id).collect())
        })
    }

    /// Keeps what a linked device calls itself, for when it is offline.
    pub fn learn(&self, addr: IpAddr, id: &str, name: &str) {
        if self.data.read().links.iter().any(|l| l.addr == addr && (l.id != id || l.name != name)) {
            let _ = self.update(|d| {
                for l in d.links.iter_mut().filter(|l| l.addr == addr) {
                    (l.id, l.name) = (id.into(), name.into());
                }
            });
        }
    }

    /// Lets a browser on this computer list your devices, and nothing else.
    pub fn list_key(&self) -> String {
        hash(&format!("list {}", self.admin_token()))
    }

    pub fn seen(&self, id: &str) {
        let _ = self.update(|d| {
            if let Some(g) = d.grants.iter_mut().find(|g| g.id == id) {
                g.last_seen = now();
            }
        });
    }

    pub fn set_permissions(&self, id: &str, permissions: Permissions) -> Result<bool> {
        self.update(|d| match d.grants.iter_mut().find(|g| g.id == id) {
            Some(g) => {
                g.permissions = permissions.possible();
                true
            }
            None => false,
        })
    }

    pub fn revoke(&self, id: &str) -> Result<bool> {
        self.update(|d| {
            let before = d.grants.len();
            d.grants.retain(|g| g.id != id);
            d.grants.len() != before
        })
    }
}

fn default_name() -> String {
    #[cfg(target_os = "macos")]
    if let Ok(out) = std::process::Command::new("/usr/sbin/scutil").args(["--get", "ComputerName"]).output() {
        let name = String::from_utf8_lossy(&out.stdout);
        if out.status.success() && !name.trim().is_empty() {
            return clean_name(&name);
        }
    }
    let host = hostname::get().map(|h| h.to_string_lossy().into_owned()).unwrap_or_default();
    clean_name(host.split('.').next().unwrap_or_default())
}

pub fn clean_name(name: &str) -> String {
    let name: String = name.chars().filter(|c| !c.is_control()).take(60).collect();
    match name.trim() {
        "" => "Unnamed device".into(),
        n => n.into(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_token_only_works_from_the_node_that_paired() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let (grant, token) = store.allow("Phone", Some("node-a".into()), None, Permissions::default()).unwrap();
        assert_eq!(store.verify(&token, Some("node-a")).unwrap().id, grant.id);
        assert!(store.verify(&token, Some("node-b")).is_none());
        assert!(store.verify(&token, None).is_none());
        assert!(store.verify("wrong", Some("node-a")).is_none());
    }

    #[test]
    fn grants_survive_a_restart_and_revocation_is_permanent() {
        let dir = tempfile::tempdir().unwrap();
        let (id, token) = {
            let store = Store::open(dir.path()).unwrap();
            let (g, t) = store.allow("Phone", None, None, Permissions::default()).unwrap();
            (g.id, t)
        };
        let store = Store::open(dir.path()).unwrap();
        assert!(store.verify(&token, None).is_some());
        assert!(store.revoke(&id).unwrap());
        drop(store);
        assert!(Store::open(dir.path()).unwrap().verify(&token, None).is_none());
    }

    #[test]
    fn the_token_itself_is_never_written() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let (_, token) = store.allow("Phone", None, None, Permissions::default()).unwrap();
        let raw = std::fs::read_to_string(dir.path().join("tandem.json")).unwrap();
        assert!(!raw.contains(&token));
    }

    #[test]
    fn a_damaged_file_is_reported_not_replaced() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("tandem.json"), "{oops").unwrap();
        assert!(Store::open(dir.path()).is_err());
        assert_eq!(std::fs::read_to_string(dir.path().join("tandem.json")).unwrap(), "{oops");
    }

    #[test]
    fn unlinking_a_device_also_ends_its_access() {
        let dir = tempfile::tempdir().unwrap();
        let store = Store::open(dir.path()).unwrap();
        let addr = IpAddr::from([100, 64, 0, 9]);
        let (_, token) = store.allow("Phone", Some("n".into()), Some(addr), Permissions::default()).unwrap();
        let link = Link { at: 5, ..Link::new(addr, "Phone", "android") };
        store.merge_links(vec![link.clone()], None).unwrap();
        assert!(store.verify(&token, Some("n")).is_some());
        assert_eq!(store.merge_links(vec![Link { at: 6, gone: true, ..link }], None).unwrap().unwrap().len(), 1);
        assert!(store.verify(&token, Some("n")).is_none());
    }
}
