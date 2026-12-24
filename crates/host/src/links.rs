//! Your own devices, linked so that each may use the others without asking again.
//!
//! Every device keeps the whole list and passes it on, so there is no server. A
//! list is only ever taken from a device already on it, Tailscale says who that
//! is, and a computer still refuses anything signed in to another account.

use crate::{Host, server, store::{clean_name, now}, tailnet::is_tailnet};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{net::IpAddr, sync::Arc, time::Duration};

const MOST: usize = 100;
/// Devices that were off when something changed hear about it by now.
const AGAIN: Duration = Duration::from_secs(15 * 60);

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Link {
    /// Its first Tailscale address, which stays the same for as long as it is signed in.
    pub addr: IpAddr,
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub os: String,
    /// When it was last linked or unlinked. The latest decision wins everywhere.
    #[serde(default)]
    pub at: u64,
    #[serde(default)]
    pub gone: bool,
}

impl Link {
    pub fn new(addr: IpAddr, name: &str, os: &str) -> Self {
        Self { addr, id: String::new(), name: clean_name(name), os: os.into(), at: now(), gone: false }
    }
}

/// Takes the newer decision about each device. `me` is this device: once it has
/// been unlinked elsewhere, the rest of its list means nothing any more.
pub fn merge(list: &mut Vec<Link>, incoming: Vec<Link>, me: Option<IpAddr>) -> bool {
    let (mut changed, latest) = (false, now());
    for mut new in incoming.into_iter().filter(|l| is_tailnet(l.addr)) {
        // A clock set wrong must not make a decision permanent.
        new.at = new.at.min(latest);
        new.name = clean_name(&new.name);
        new.id = new.id.chars().filter(char::is_ascii_alphanumeric).take(64).collect();
        new.os = new.os.chars().filter(char::is_ascii_alphanumeric).take(20).collect();
        let room = list.len() < MOST;
        match list.iter_mut().find(|l| l.addr == new.addr) {
            // On a tie, unlinking wins.
            Some(old) if new.at > old.at || (new.at == old.at && new.gone && !old.gone) => *old = new,
            Some(_) => continue,
            None if room => list.push(new),
            None => continue,
        }
        changed = true;
    }
    if list.iter().any(|l| Some(l.addr) == me && l.gone) && list.iter().any(|l| !l.gone) {
        list.retain(|l| Some(l.addr) == me);
        changed = true;
    }
    changed
}

/// Tells the other devices about changes, and hears about theirs.
pub async fn keep(host: Arc<Host>) {
    loop {
        let heard = host.relink.notified();
        let me = host.address();
        if me.is_some() {
            let others: Vec<IpAddr> = host.store.links().iter().map(|l| l.addr).filter(|a| Some(*a) != me).collect();
            let tell = others.into_iter().map(async |addr| {
                let body = json!({"links": host.store.links()});
                let Some(reply) = server::ask(addr, "POST", "/api/links", Some(&body)).await else { return };
                if let Ok(links) = serde_json::from_value(reply["links"].clone()) {
                    host.merge_links(links);
                }
            });
            futures_util::future::join_all(tell).await;
        }
        let wait = if me.is_some() { AGAIN } else { Duration::from_secs(5) };
        let _ = tokio::time::timeout(wait, heard).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn link(n: u8, at: u64, gone: bool) -> Link {
        Link { at, gone, ..Link::new(IpAddr::from([100, 64, 0, n]), "Desk", "linux") }
    }

    #[test]
    fn the_latest_decision_wins_in_any_order() {
        let (on, off) = (link(1, 10, false), link(1, 20, true));
        for order in [[on.clone(), off.clone()], [off, on]] {
            let mut list = vec![];
            for l in order {
                merge(&mut list, vec![l], None);
            }
            assert!(list.len() == 1 && list[0].gone);
        }
    }

    #[test]
    fn hearing_the_same_list_again_changes_nothing() {
        let mut list = vec![];
        assert!(merge(&mut list, vec![link(1, 10, false), link(2, 10, false)], None));
        let again = list.clone();
        assert!(!merge(&mut list, again, None));
    }

    #[test]
    fn a_device_that_was_unlinked_forgets_the_others_but_can_return() {
        let me = Some(link(1, 0, false).addr);
        let mut list = vec![link(1, 10, false), link(2, 10, false)];
        assert!(merge(&mut list, vec![link(1, 20, true)], me));
        assert!(list.iter().all(|l| l.gone));
        merge(&mut list, vec![link(1, 30, false), link(2, 10, false)], me);
        assert_eq!(list.iter().filter(|l| !l.gone).count(), 2);
    }

    #[test]
    fn only_tailscale_addresses_and_sane_times_are_kept() {
        let mut list = vec![];
        assert!(!merge(&mut list, vec![Link::new(IpAddr::from([192, 168, 1, 2]), "x", "")], None));
        merge(&mut list, vec![link(1, u64::MAX, false)], None);
        assert!(list[0].at <= now());
    }
}
