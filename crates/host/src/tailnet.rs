//! What Tailscale knows: our own addresses, our owner, our other devices, and
//! who is on the other end of a connection. Uses the installed Tailscale CLI,
//! so Tandem never holds a Tailscale credential.

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    net::{IpAddr, SocketAddr},
};

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Identity {
    pub node: String,
    pub name: String,
    pub same_owner: bool,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Peer {
    pub name: String,
    pub os: String,
    pub addr: IpAddr,
    pub online: bool,
}

#[derive(Clone, Debug, Default)]
pub struct Status {
    pub addrs: Vec<IpAddr>,
    pub user: u64,
    pub peers: Vec<Peer>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Problem {
    NotInstalled,
    SignedOut,
    Stopped,
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct RawStatus {
    backend_state: String,
    #[serde(rename = "Self")]
    me: Option<RawNode>,
    #[serde(default)]
    peer: Option<HashMap<String, RawNode>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct RawNode {
    #[serde(default)]
    host_name: String,
    #[serde(rename = "DNSName", default)]
    dns_name: String,
    #[serde(rename = "OS", default)]
    os: String,
    #[serde(rename = "UserID", default)]
    user_id: u64,
    #[serde(rename = "TailscaleIPs", default)]
    ips: Option<Vec<IpAddr>>,
    #[serde(default)]
    online: bool,
    #[serde(default)]
    tags: Option<Vec<String>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct RawWhois {
    node: RawWhoisNode,
}
#[derive(Deserialize)]
#[serde(rename_all = "PascalCase")]
struct RawWhoisNode {
    #[serde(rename = "StableID")]
    stable_id: String,
    #[serde(default)]
    computed_name: String,
    #[serde(default)]
    user: u64,
    #[serde(default)]
    tags: Option<Vec<String>>,
}

pub fn is_tailnet(ip: IpAddr) -> bool {
    match ip.to_canonical() {
        IpAddr::V4(v4) => v4.octets()[0] == 100 && (64..128).contains(&v4.octets()[1]),
        IpAddr::V6(v6) => v6.segments()[..3] == [0xfd7a, 0x115c, 0xa1e0],
    }
}

#[cfg(not(target_os = "android"))]
pub use daemon::{status, whois};
#[cfg(not(target_os = "android"))]
mod daemon {
    use super::*;
    use anyhow::bail;
    use std::{path::PathBuf, process::Stdio, time::Duration};
    use tokio::process::Command;

    fn cli() -> Option<PathBuf> {
        let known: &[&str] = if cfg!(target_os = "macos") {
            &["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
        } else if cfg!(windows) {
            &[r"C:\Program Files\Tailscale\tailscale.exe"]
        } else {
            &["/usr/bin/tailscale", "/usr/local/bin/tailscale", "/usr/sbin/tailscale", "/snap/bin/tailscale", "/run/current-system/sw/bin/tailscale"]
        };
        known.iter().map(PathBuf::from).find(|p| p.exists())
    }

    async fn run(args: &[&str]) -> Result<Vec<u8>> {
        let cli = cli().context("Tailscale is not installed")?;
        let mut cmd = Command::new(cli);
        cmd.args(args).env("TAILSCALE_BE_CLI", "1").stdin(Stdio::null()).kill_on_drop(true);
        #[cfg(windows)]
        cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
        let out = tokio::time::timeout(Duration::from_secs(5), cmd.output()).await.context("Tailscale did not answer")??;
        if !out.status.success() && out.stdout.is_empty() {
            bail!("Tailscale: {}", String::from_utf8_lossy(&out.stderr).trim());
        }
        Ok(out.stdout)
    }

    pub async fn status() -> Result<Status, Problem> {
        if cli().is_none() {
            return Err(Problem::NotInstalled);
        }
        let raw = run(&["status", "--json"]).await.map_err(|_| Problem::Stopped)?;
        parse_status(&raw)
    }

    /// Asks the local Tailscale daemon who owns this connection. WireGuard has
    /// already authenticated the address; nothing the client says is involved.
    pub async fn whois(peer: SocketAddr, my_user: u64) -> Result<Identity> {
        let raw = run(&["whois", "--json", &peer.to_string()]).await?;
        parse_whois(&raw, my_user)
    }
}

#[cfg(target_os = "android")]
pub use sandboxed::{status, whois};
/// Android keeps apps apart, so Tailscale's app cannot be asked anything. What
/// remains is enough: only its tunnel delivers these addresses, and each belongs
/// to one device. Nobody counts as the owner, so every new device needs a code.
#[cfg(target_os = "android")]
mod sandboxed {
    use super::*;

    pub async fn status() -> Result<Status, Problem> {
        let mut addrs: Vec<IpAddr> = if_addrs::get_if_addrs().map_err(|_| Problem::Stopped)?.into_iter().map(|i| i.ip()).filter(|ip| is_tailnet(*ip)).collect();
        addrs.sort_by_key(|ip| ip.is_ipv6());
        if addrs.is_empty() { Err(Problem::Stopped) } else { Ok(Status { addrs, user: 0, peers: vec![] }) }
    }

    pub async fn whois(peer: SocketAddr, _: u64) -> Result<Identity> {
        Ok(Identity { node: format!("address:{}", peer.ip()), name: String::new(), same_owner: false })
    }
}

#[cfg_attr(target_os = "android", allow(dead_code))]
fn parse_status(raw: &[u8]) -> Result<Status, Problem> {
    let raw: RawStatus = serde_json::from_slice(raw).map_err(|_| Problem::Stopped)?;
    match raw.backend_state.as_str() {
        "Running" => {}
        "NeedsLogin" | "NeedsMachineAuth" => return Err(Problem::SignedOut),
        _ => return Err(Problem::Stopped),
    }
    let me = raw.me.ok_or(Problem::Stopped)?;
    let mut peers: Vec<Peer> = raw
        .peer
        .unwrap_or_default()
        .into_values()
        .filter(|p| p.user_id == me.user_id && p.tags.as_ref().is_none_or(Vec::is_empty))
        .filter_map(|p| {
            let addr = *p.ips.as_ref()?.first()?;
            let dns = p.dns_name.split('.').next().unwrap_or_default().to_owned();
            // Phones often report "localhost" as their hostname.
            let name = if p.host_name.is_empty() || p.host_name == "localhost" { dns } else { p.host_name };
            Some(Peer { name, os: p.os, addr, online: p.online })
        })
        .collect();
    peers.sort_by(|a, b| b.online.cmp(&a.online).then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase())));
    Ok(Status { addrs: me.ips.unwrap_or_default(), user: me.user_id, peers })
}

#[cfg_attr(target_os = "android", allow(dead_code))]
fn parse_whois(raw: &[u8], my_user: u64) -> Result<Identity> {
    let who: RawWhois = serde_json::from_slice(raw).context("unknown Tailscale device")?;
    let tagged = who.node.tags.is_some_and(|t| !t.is_empty());
    Ok(Identity {
        node: who.node.stable_id,
        name: who.node.computed_name,
        same_owner: my_user != 0 && who.node.user == my_user && !tagged,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_tailscale_ranges_count() {
        for (ip, want) in [
            ("100.64.0.1", true), ("100.127.255.254", true), ("100.128.0.1", false), ("100.63.0.1", false),
            ("192.168.1.2", false), ("127.0.0.1", false), ("fd7a:115c:a1e0::1", true), ("fd00::1", false),
            ("::ffff:100.64.0.1", true),
        ] {
            assert_eq!(is_tailnet(ip.parse().unwrap()), want, "{ip}");
        }
    }

    #[test]
    fn status_lists_only_the_owners_untagged_devices() {
        let raw = br#"{"BackendState":"Running","Self":{"UserID":7,"TailscaleIPs":["100.64.0.1"]},
          "Peer":{"a":{"HostName":"Desk","OS":"linux","UserID":7,"TailscaleIPs":["100.64.0.2"],"Online":false},
                  "b":{"HostName":"localhost","DNSName":"pixel.x.ts.net.","OS":"android","UserID":7,"TailscaleIPs":["100.64.0.3"],"Online":true},
                  "c":{"HostName":"Theirs","UserID":8,"TailscaleIPs":["100.64.0.4"],"Online":true},
                  "d":{"HostName":"Server","UserID":7,"Tags":["tag:x"],"TailscaleIPs":["100.64.0.5"],"Online":true}}}"#;
        let s = parse_status(raw).unwrap();
        assert_eq!(s.peers.iter().map(|p| p.name.as_str()).collect::<Vec<_>>(), ["pixel", "Desk"]);
    }

    #[test]
    fn signed_out_is_told_apart_from_stopped() {
        assert_eq!(parse_status(br#"{"BackendState":"NeedsLogin"}"#).unwrap_err(), Problem::SignedOut);
        assert_eq!(parse_status(br#"{"BackendState":"Stopped"}"#).unwrap_err(), Problem::Stopped);
    }

    #[test]
    fn tagged_and_foreign_nodes_are_not_the_owner() {
        let who = |json: &str| parse_whois(json.as_bytes(), 7).unwrap().same_owner;
        assert!(who(r#"{"Node":{"StableID":"n1","User":7}}"#));
        assert!(!who(r#"{"Node":{"StableID":"n1","User":8}}"#));
        assert!(!who(r#"{"Node":{"StableID":"n1","User":7,"Tags":["tag:ci"]}}"#));
        assert!(parse_whois(b"peer not found", 7).is_err());
    }
}
