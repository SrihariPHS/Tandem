//! The network side. Listens on loopback and this computer's Tailscale
//! addresses only, and asks Tailscale who every caller is.

use crate::{
    Host, input,
    links::{self, Link},
    pairing::{Gone, Outcome, Refusal},
    screen, session,
    store::{Permissions, clean_name, same},
    tailnet::{self, Identity, is_tailnet},
};
use anyhow::Result;
use axum::{
    Extension, Json, Router,
    body::Body,
    extract::{ConnectInfo, DefaultBodyLimit, Path, Query, Request, State, WebSocketUpgrade, ws::Message},
    http::{HeaderMap, HeaderValue, Method, StatusCode, Uri, header},
    middleware::{self, Next},
    response::{IntoResponse, Response},
    routing::{get, patch, post},
};
use futures_util::StreamExt;
use parking_lot::Mutex;
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    sync::{Arc, OnceLock},
    time::{Duration, Instant},
};
use tokio::{io::AsyncWriteExt, net::TcpListener};

/// Fixed, so your other computers know where to look. Tests may move it.
pub fn port() -> u16 {
    static PORT: OnceLock<u16> = OnceLock::new();
    *PORT.get_or_init(|| std::env::var("TANDEM_PORT").ok().and_then(|p| p.parse().ok()).unwrap_or(48800))
}
const VERSION: u32 = 1;
const WHOIS_LIFE: Duration = Duration::from_secs(30);
const DIRECTORY_LIFE: Duration = Duration::from_secs(5);

#[derive(rust_embed::RustEmbed)]
#[folder = "../../ui/dist"]
#[allow_missing = true]
struct Ui;

#[derive(Default)]
pub struct Tailnet {
    status: Mutex<Option<Result<tailnet::Status, tailnet::Problem>>>,
    known: Mutex<HashMap<IpAddr, (Identity, Instant)>>,
    directory: tokio::sync::Mutex<Option<(Instant, Vec<Value>)>>,
}

impl Tailnet {
    pub fn status(&self) -> Option<Result<tailnet::Status, tailnet::Problem>> {
        self.status.lock().clone()
    }

    async fn identify(&self, peer: SocketAddr) -> Option<Identity> {
        if let Some((id, at)) = self.known.lock().get(&peer.ip())
            && at.elapsed() < WHOIS_LIFE
        {
            return Some(id.clone());
        }
        let user = self.status()?.ok()?.user;
        let id = tailnet::whois(peer, user).await.ok()?;
        self.known.lock().insert(peer.ip(), (id.clone(), Instant::now()));
        Some(id)
    }
}

/// Who is calling. `node` is `None` only for this computer itself.
#[derive(Clone, Debug)]
struct Caller {
    node: Option<Identity>,
    addr: IpAddr,
}

impl Caller {
    /// One of the devices this one is linked with. Android cannot ask Tailscale
    /// whose a device is, but only its tunnel delivers from these addresses.
    fn linked(&self, host: &Host) -> bool {
        self.node.as_ref().is_some_and(|n| n.same_owner || cfg!(target_os = "android")) && host.linked(self.addr)
    }

    fn node_id(&self) -> Option<&str> {
        self.node.as_ref().map(|n| n.node.as_str())
    }
}

struct Refused(StatusCode, &'static str, String);

impl IntoResponse for Refused {
    fn into_response(self) -> Response {
        (self.0, Json(json!({"error": self.1, "message": self.2}))).into_response()
    }
}

fn refuse(status: StatusCode, code: &'static str, message: &str) -> Refused {
    Refused(status, code, message.into())
}

fn failed(e: anyhow::Error) -> Refused {
    tracing::error!("{e:#}");
    refuse(StatusCode::INTERNAL_SERVER_ERROR, "failed", "Something went wrong on that device.")
}

type Answer<T = Json<Value>> = Result<T, Refused>;

fn split_host(authority: &str) -> (String, Option<u16>) {
    let (host, port) = match authority.rsplit_once(':') {
        Some((h, p)) if !h.contains(':') || h.ends_with(']') => (h, p.parse().ok()),
        _ => (authority, None),
    };
    (host.trim_matches(['[', ']']).trim_end_matches('.').to_ascii_lowercase(), port)
}

/// A public name that points at a private address is how a website attacks a
/// local service, so only addresses and names that cannot be public are served.
fn private_host(host: &str) -> bool {
    match host.parse::<IpAddr>() {
        Ok(ip) => is_tailnet(ip) || ip.is_loopback(),
        Err(_) => host == "localhost" || (!host.is_empty() && !host.contains('.')) || host.ends_with(".ts.net"),
    }
}

/// Tandem's own pages may call another of your computers; other sites may not.
fn own_origin(origin: &str) -> bool {
    if matches!(origin, "tandem://app" | "https://app.tandem.invalid") {
        return true;
    }
    let Some(authority) = origin.strip_prefix("http://").or_else(|| origin.strip_prefix("https://")) else { return false };
    let (host, at) = split_host(authority);
    at == Some(port()) && private_host(&host)
}

async fn gate(State(host): State<Arc<Host>>, ConnectInfo(peer): ConnectInfo<SocketAddr>, mut request: Request, next: Next) -> Response {
    let ip = peer.ip().to_canonical();
    let named = request
        .headers()
        .get(header::HOST)
        .and_then(|h| h.to_str().ok())
        .or(request.uri().authority().map(|a| a.as_str()))
        .map(|h| split_host(h).0);
    if !(ip.is_loopback() || is_tailnet(ip)) || !named.is_some_and(|h| private_host(&h)) {
        return StatusCode::FORBIDDEN.into_response();
    }
    let origin = request.headers().get(header::ORIGIN).cloned();
    if let Some(o) = &origin
        && !o.to_str().is_ok_and(own_origin)
    {
        return StatusCode::FORBIDDEN.into_response();
    }
    let mut response = if request.method() == Method::OPTIONS {
        StatusCode::NO_CONTENT.into_response()
    } else if ip.is_loopback() {
        request.extensions_mut().insert(Caller { node: None, addr: ip });
        next.run(request).await
    } else {
        match host.tailnet.identify(SocketAddr::new(ip, peer.port())).await {
            Some(node) => {
                request.extensions_mut().insert(Caller { node: Some(node), addr: ip });
                next.run(request).await
            }
            None => refuse(StatusCode::FORBIDDEN, "unknown", "Tailscale does not recognise this device.").into_response(),
        }
    };
    let h = response.headers_mut();
    if let Some(o) = origin {
        h.insert(header::ACCESS_CONTROL_ALLOW_ORIGIN, o);
        h.insert(header::VARY, HeaderValue::from_static("Origin"));
        h.insert(header::ACCESS_CONTROL_ALLOW_HEADERS, HeaderValue::from_static("authorization, content-type"));
        h.insert(header::ACCESS_CONTROL_ALLOW_METHODS, HeaderValue::from_static("GET, POST, PATCH, DELETE"));
        h.insert(header::ACCESS_CONTROL_MAX_AGE, HeaderValue::from_static("600"));
    }
    h.insert(header::X_CONTENT_TYPE_OPTIONS, HeaderValue::from_static("nosniff"));
    h.insert(header::REFERRER_POLICY, HeaderValue::from_static("no-referrer"));
    response
}

fn bearer(headers: &HeaderMap) -> Option<&str> {
    headers.get(header::AUTHORIZATION)?.to_str().ok()?.strip_prefix("Bearer ")
}

fn authorise(host: &Host, caller: &Caller, token: Option<&str>) -> Answer<crate::store::Grant> {
    if !host.store.enabled() {
        return Err(refuse(StatusCode::FORBIDDEN, "off", "Connections are switched off on that device."));
    }
    let grant = token
        .and_then(|t| host.store.verify(t, caller.node_id()))
        .ok_or_else(|| refuse(StatusCode::UNAUTHORIZED, "unpaired", "This device is not allowed yet."))?;
    if grant.addr.is_none() && caller.node.is_some() {
        host.store.located(&grant.id, caller.addr);
    }
    Ok(grant)
}

async fn hello(State(host): State<Arc<Host>>) -> Json<Value> {
    Json(json!({
        "product": "tandem", "version": VERSION, "id": host.store.id(), "name": host.store.name(),
        "os": std::env::consts::OS, "enabled": host.store.enabled(),
    }))
}

#[derive(Deserialize)]
struct PairBody {
    #[serde(default)]
    name: String,
    code: Option<String>,
    /// Only if no one has to be asked.
    #[serde(default)]
    quiet: bool,
}

fn paired(host: &Host, grant: String, token: String) -> Json<Value> {
    Json(json!({"status": "allowed", "token": token, "grant": grant, "id": host.store.id(), "name": host.store.name()}))
}

async fn pair(State(host): State<Arc<Host>>, Extension(caller): Extension<Caller>, Json(body): Json<PairBody>) -> Answer {
    if !host.store.enabled() {
        return Err(refuse(StatusCode::FORBIDDEN, "off", "Connections are switched off on that device."));
    }
    // Tailscale's name for the device, not the one it claims for itself.
    let name = caller.node.as_ref().filter(|n| !n.name.is_empty()).map(|n| clean_name(&n.name)).unwrap_or_else(|| clean_name(&body.name));
    if let Some(code) = body.code {
        let Some((permissions, link)) = host.pairing.redeem(&code) else {
            host.touch();
            return Err(refuse(StatusCode::FORBIDDEN, "badCode", "That code did not work. Ask for a new one on the device you’re connecting to."));
        };
        let (grant, token) = host.store.allow(&name, caller.node_id().map(Into::into), caller.node.is_some().then_some(caller.addr), permissions).map_err(failed)?;
        // A code can be given to a friend. Only your own devices are ever linked.
        if link && caller.node.as_ref().is_some_and(|n| n.same_owner) {
            host.link(vec![Link::new(caller.addr, &name, "")]);
        }
        host.touch();
        return Ok(paired(&host, grant.id, token));
    }
    if caller.linked(&host) {
        // The name it goes by among your devices, when Tailscale gives none here.
        let name = if caller.node.as_ref().is_some_and(|n| n.name.is_empty()) { host.store.links().into_iter().find(|l| l.addr == caller.addr).map_or(name, |l| l.name) } else { name };
        let (grant, token) = host.store.allow(&name, caller.node_id().map(Into::into), Some(caller.addr), Permissions::default()).map_err(failed)?;
        host.touch();
        return Ok(paired(&host, grant.id, token));
    }
    if body.quiet {
        return Err(refuse(StatusCode::FORBIDDEN, "notLinked", "That device is not linked with this one."));
    }
    let Some(node) = caller.node.filter(|n| n.same_owner) else {
        return Err(refuse(StatusCode::FORBIDDEN, "needsCode", "Enter the code shown in Tandem on the device you’re connecting to."));
    };
    match host.pairing.ask(&name, &node.node, Some(caller.addr)) {
        Ok(ticket) => {
            host.touch();
            Ok(Json(json!({"status": "waiting", "ticket": ticket})))
        }
        Err(Refusal::CoolDown) => Err(refuse(StatusCode::TOO_MANY_REQUESTS, "denied", "Someone there said no. You can ask again in a minute.")),
        Err(Refusal::Busy) => Err(refuse(StatusCode::TOO_MANY_REQUESTS, "busy", "Too many devices are asking at once. Try again soon.")),
    }
}

#[derive(Deserialize)]
struct Ticket {
    ticket: String,
}

async fn pair_wait(State(host): State<Arc<Host>>, Extension(caller): Extension<Caller>, Json(body): Json<Ticket>) -> Answer {
    let node = caller.node_id().unwrap_or_default().to_owned();
    let mut changes = host.changes();
    let deadline = tokio::time::Instant::now() + Duration::from_secs(25);
    loop {
        changes.borrow_and_update();
        match host.pairing.collect(&body.ticket, &node) {
            Ok(Some(Outcome::Allowed { grant, token })) => return Ok(paired(&host, grant, token)),
            Ok(Some(Outcome::Denied)) => return Ok(Json(json!({"status": "denied"}))),
            Err(Gone) => return Ok(Json(json!({"status": "expired"}))),
            Ok(None) => {}
        }
        if tokio::time::timeout_at(deadline, changes.changed()).await.is_err() {
            return Ok(Json(json!({"status": "waiting"})));
        }
    }
}

async fn socket(State(host): State<Arc<Host>>, Extension(caller): Extension<Caller>, ws: WebSocketUpgrade) -> Response {
    ws.max_message_size(2 << 20).on_upgrade(async move |mut socket| {
        #[derive(Deserialize)]
        struct Auth {
            token: String,
        }
        // Browsers cannot set headers on a WebSocket, so the token comes first.
        let first = tokio::time::timeout(Duration::from_secs(10), socket.next()).await;
        let token = match first {
            Ok(Some(Ok(Message::Text(t)))) => serde_json::from_str::<Auth>(&t).ok().map(|a| a.token),
            _ => None,
        };
        match authorise(&host, &caller, token.as_deref()) {
            Ok(grant) => session::run(host, socket, grant, caller.node.is_none()).await,
            Err(Refused(_, code, _)) => {
                let frame = axum::extract::ws::CloseFrame { code: 4003, reason: code.into() };
                let _ = socket.send(Message::Close(Some(frame))).await;
            }
        }
    })
}

/// Your other devices, and which of them answer to Tandem.
async fn devices(State(host): State<Arc<Host>>, Extension(caller): Extension<Caller>, headers: HeaderMap) -> Answer {
    let here = is_admin(&host, &caller, &headers) || (caller.node.is_none() && bearer(&headers).is_some_and(|t| same(t, &host.store.list_key())));
    if !here {
        authorise(&host, &caller, bearer(&headers))?;
    }
    let mut list = directory(&host).await?;
    // Mark the caller on this copy only. The cached directory is shared by all viewers.
    for device in &mut list {
        if (here && device["here"] == true) || device["addr"] == caller.addr.to_string() {
            device["current"] = true.into();
        }
    }
    if here || caller.linked(&host) {
        return Ok(Json(json!({"devices": list})));
    }
    // Which devices are linked is only for those that are.
    let list: Vec<Value> = list.into_iter().map(|mut d| { d["linked"] = false.into(); d }).filter(|d| d["online"] == true || d["listed"] == true).collect();
    Ok(Json(json!({"devices": list})))
}

async fn directory(host: &Host) -> Answer<Vec<Value>> {
    let mut cache = host.tailnet.directory.lock().await;
    if let Some((at, list)) = cache.as_ref()
        && at.elapsed() < DIRECTORY_LIFE
    {
        return Ok(list.clone());
    }
    let status = tailnet::status().await.map_err(|_| refuse(StatusCode::SERVICE_UNAVAILABLE, "tailscale", "Tailscale is not running on that device."))?;
    let me = status.addrs.first().copied();
    let links: Vec<Link> = host.store.links().into_iter().filter(|l| !l.gone && Some(l.addr) != me).collect();
    let mut peers: Vec<(tailnet::Peer, bool)> = status.peers.into_iter().map(|p| (p, true)).collect();
    // Android only knows its linked devices, and learns whether they are on by asking them.
    for l in &links {
        if !peers.iter().any(|(p, _)| p.addr == l.addr) {
            peers.push((tailnet::Peer { name: l.name.clone(), os: l.os.clone(), addr: l.addr, online: false }, false));
        }
    }
    let links = &links;
    let probes = peers.into_iter().map(async |(mut p, listed)| {
        let tandem = if p.online || !listed { ask_hello(p.addr).await } else { None };
        p.online |= tandem.is_some();
        let link = links.iter().find(|l| l.addr == p.addr);
        if let (Some(_), Some(t)) = (link, &tandem) {
            host.store.learn(p.addr, t["id"].as_str().unwrap_or_default(), t["name"].as_str().unwrap_or_default());
        }
        if let Some(l) = link.filter(|l| tandem.is_none() && !l.name.is_empty()) {
            p.name = l.name.clone();
        }
        let known = link.map(|l| l.id.clone()).filter(|id| !id.is_empty());
        json!({"name": tandem.as_ref().and_then(|t| t["name"].as_str()).unwrap_or(&p.name), "os": p.os, "addr": p.addr,
               "online": p.online, "id": tandem.as_ref().map(|t| t["id"].clone()).or(known.map(Into::into)), "tandem": tandem.is_some(),
               "linked": link.is_some(), "listed": listed})
    });
    let mut list = futures_util::future::join_all(probes).await;
    if let Some(me) = me {
        list.push(json!({"name": host.store.name(), "os": std::env::consts::OS, "addr": me, "online": true, "id": host.store.id(), "tandem": true, "linked": true, "listed": true, "here": true}));
    }
    *cache = Some((Instant::now(), list.clone()));
    Ok(list)
}

#[derive(Deserialize)]
struct Links {
    links: Vec<Link>,
}

/// Two linked devices comparing lists.
async fn compare(State(host): State<Arc<Host>>, Extension(caller): Extension<Caller>, Json(body): Json<Links>) -> Answer {
    if !caller.linked(&host) {
        return Err(refuse(StatusCode::FORBIDDEN, "notLinked", "That device is not linked with this one."));
    }
    host.merge_links(body.links);
    Ok(Json(json!({"links": host.store.links()})))
}

/// A one-off request to a peer. Its reply is untrusted, so only names are kept.
async fn ask_hello(addr: IpAddr) -> Option<Value> {
    let v = ask(addr, "GET", "/api/hello", None).await?;
    if v["product"] != "tandem" {
        return None;
    }
    Some(json!({"id": clean_name(v["id"].as_str()?), "name": clean_name(v["name"].as_str()?)}))
}

pub async fn ask(addr: IpAddr, method: &str, path: &str, body: Option<&Value>) -> Option<Value> {
    use tokio::io::AsyncReadExt;
    let body = body.map(Value::to_string).unwrap_or_default();
    // Checking who is calling takes the other side a moment.
    tokio::time::timeout(Duration::from_millis(if body.is_empty() { 1200 } else { 8000 }), async {
        let mut s = tokio::net::TcpStream::connect((addr, port())).await.ok()?;
        let host = SocketAddr::new(addr, port());
        s.write_all(format!("{method} {path} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}", body.len()).as_bytes()).await.ok()?;
        let mut raw = Vec::new();
        s.take(64 * 1024).read_to_end(&mut raw).await.ok()?;
        let text = String::from_utf8(raw).ok()?;
        serde_json::from_str(text.split_once("\r\n\r\n")?.1).ok()
    })
    .await
    .ok()
    .flatten()
}

#[derive(Deserialize)]
struct FileName {
    name: String,
}

fn safe_file_name(name: &str) -> String {
    let base = name.rsplit(['/', '\\']).next().unwrap_or_default();
    let clean: String = base.chars().filter(|c| !c.is_control() && !r#"<>:"|?*"#.contains(*c)).take(120).collect();
    let clean = clean.trim().trim_start_matches('.').trim_end_matches(['.', ' ']);
    if clean.is_empty() { "file".into() } else { clean.into() }
}

fn free_path(dir: &std::path::Path, name: &str) -> std::path::PathBuf {
    let path = std::path::Path::new(name);
    let stem = path.file_stem().unwrap_or_default().to_string_lossy();
    let ext = path.extension().map(|e| format!(".{}", e.to_string_lossy())).unwrap_or_default();
    (1..).map(|n| dir.join(if n == 1 { name.into() } else { format!("{stem} ({n}){ext}") })).find(|p| !p.exists()).expect("an unused name")
}

async fn upload(State(host): State<Arc<Host>>, Extension(caller): Extension<Caller>, headers: HeaderMap, Query(q): Query<FileName>, body: Body) -> Answer {
    let grant = authorise(&host, &caller, bearer(&headers))?;
    if !grant.permissions.files {
        return Err(refuse(StatusCode::FORBIDDEN, "notAllowed", "Sending files is not allowed for this device."));
    }
    let dir = std::env::var_os("TANDEM_FILES_DIR").map(Into::into).unwrap_or_else(|| std::env::home_dir().unwrap_or_default().join("Downloads"));
    let save = async {
        tokio::fs::create_dir_all(&dir).await?;
        let partial = dir.join(format!(".tandem-{}.part", crate::store::random_hex(8)));
        let written = async {
            let mut file = tokio::fs::File::create_new(&partial).await?;
            let mut chunks = body.into_data_stream();
            while let Some(chunk) = chunks.next().await {
                file.write_all(&chunk?).await?;
                // Taking the permission away stops a transfer already running.
                if !host.store.enabled() || !host.store.grant(&grant.id).is_some_and(|g| g.permissions.files) {
                    anyhow::bail!("permission was withdrawn");
                }
            }
            file.flush().await?;
            file.sync_all().await?;
            if !host.store.enabled() || !host.store.grant(&grant.id).is_some_and(|g| g.permissions.files) {
                anyhow::bail!("permission was withdrawn");
            }
            let target = free_path(&dir, &safe_file_name(&q.name));
            tokio::fs::rename(&partial, &target).await?;
            Ok(target)
        }
        .await;
        if written.is_err() {
            let _ = tokio::fs::remove_file(&partial).await;
        }
        written
    };
    let target = save.await.map_err(failed)?;
    Ok(Json(json!({"saved": target.file_name().map(|n| n.to_string_lossy())})))
}

fn is_admin(host: &Host, caller: &Caller, headers: &HeaderMap) -> bool {
    caller.node.is_none() && bearer(headers).is_some_and(|t| same(t, &host.store.admin_token()))
}

/// Settings are only ever changed at the computer itself, by its own user.
async fn admin_only(State(host): State<Arc<Host>>, Extension(caller): Extension<Caller>, request: Request, next: Next) -> Response {
    if is_admin(&host, &caller, request.headers()) {
        next.run(request).await
    } else {
        refuse(StatusCode::FORBIDDEN, "local", "Change this in Tandem on the device itself.").into_response()
    }
}

#[derive(Deserialize)]
struct Since {
    #[serde(default)]
    since: u64,
}

/// Answers when something changed, so the window never has to poll.
async fn admin_state(State(host): State<Arc<Host>>, Query(q): Query<Since>) -> Json<Value> {
    let mut changes = host.changes();
    // No event says a system permission was granted, so look often during setup.
    let wait = if screen::allowed() && input::allowed() { 25 } else { 2 };
    let _ = tokio::time::timeout(Duration::from_secs(wait), changes.wait_for(|v| *v != q.since)).await;
    let version = *changes.borrow();
    let tailscale = host.tailnet.status();
    let code = host.pairing.code().map(|c| {
        let addr = match &tailscale {
            Some(Ok(s)) => s.addrs.first().copied(),
            _ => None,
        };
        let url = format!("http://{}/#pair={}", SocketAddr::new(addr.unwrap_or(Ipv4Addr::LOCALHOST.into()), port()), c.secret);
        let qr = qrcode::QrCode::new(&url).map(|q| q.render::<qrcode::render::svg::Color>().min_dimensions(240, 240).build()).unwrap_or_default();
        json!({"digits": c.digits, "url": url, "qr": qr, "expires": c.expires, "link": c.link})
    });
    Json(json!({
        "version": version, "id": host.store.id(), "name": host.store.name(), "enabled": host.store.enabled(), "os": std::env::consts::OS,
        "tailscale": match &tailscale { Some(Ok(_)) => json!("ok"), Some(Err(p)) => json!(p), None => json!("checking") },
        "address": tailscale.and_then(|s| s.ok()).and_then(|s| s.addrs.first().copied()),
        "screenAllowed": screen::allowed(), "inputAllowed": input::allowed(),
        "openAtLogin": host.shell().map(|s| s.opens_at_login()),
        "links": host.store.links().into_iter().filter(|l| host.linked(l.addr)).collect::<Vec<_>>(),
        "requests": host.pairing.waiting(), "code": code, "sessions": host.sessions(),
        "devices": host.store.grants().iter().map(|g| json!({"id": g.id, "name": g.name, "permissions": g.permissions, "lastSeen": g.last_seen,
            "linked": g.addr.map_or_else(|| host.store.links().iter().any(|l| !l.gone && l.name == g.name), |a| host.linked(a))})).collect::<Vec<_>>(),
    }))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", tag = "do")]
enum Action {
    Enable { on: bool },
    Rename { name: String },
    NewCode { permissions: Option<Permissions>, #[serde(default)] link: bool },
    CancelCode,
    Allow { request: String, permissions: Permissions, #[serde(default)] link: bool },
    Deny { request: String },
    Link { devices: Vec<Link> },
    Unlink { addr: IpAddr },
    Revoke { device: String },
    Disconnect { session: Option<String> },
    OpenAtLogin { on: bool },
    AskScreen,
    AskInput,
}

async fn admin_do(State(host): State<Arc<Host>>, Json(action): Json<Action>) -> Answer {
    match action {
        Action::Enable { on } => host.set_enabled(on).map_err(failed)?,
        Action::Rename { name } => host.store.set_name(&name).map_err(failed)?,
        Action::NewCode { permissions, link } => {
            host.pairing.new_code(permissions.unwrap_or_default(), link);
        }
        Action::CancelCode => host.pairing.cancel_code(),
        Action::Allow { request, permissions, link } => {
            let (name, node, addr) = host.pairing.node(&request).ok_or_else(|| refuse(StatusCode::GONE, "expired", "That request has expired."))?;
            let (grant, token) = host.store.allow(&name, Some(node), addr, permissions).map_err(failed)?;
            host.pairing.answer(&request, Outcome::Allowed { grant: grant.id, token });
            if let Some(addr) = addr.filter(|_| link) {
                host.link(vec![Link::new(addr, &name, "")]);
            }
        }
        Action::Deny { request } => host.pairing.answer(&request, Outcome::Denied),
        Action::Link { devices } => host.link(devices.into_iter().map(|l| Link { at: crate::store::now(), gone: false, ..l }).collect()),
        Action::Unlink { addr } => host.unlink(addr),
        Action::Revoke { device } => {
            host.revoke(&device).map_err(failed)?;
        }
        Action::Disconnect { session } => host.disconnect(session.as_deref()),
        Action::OpenAtLogin { on } => {
            if let Some(shell) = host.shell() {
                shell.open_at_login(on);
            }
        }
        Action::AskScreen => screen::ask(),
        Action::AskInput => input::ask(),
    }
    host.touch();
    Ok(Json(json!({"ok": true})))
}

async fn admin_permissions(State(host): State<Arc<Host>>, Path(id): Path<String>, Json(p): Json<Permissions>) -> Answer {
    if !host.store.set_permissions(&id, p).map_err(failed)? {
        return Err(refuse(StatusCode::NOT_FOUND, "gone", "That device is no longer on the list."));
    }
    host.touch();
    Ok(Json(json!({"ok": true})))
}

async fn page(method: Method, uri: Uri) -> Response {
    if method != Method::GET && method != Method::HEAD {
        return StatusCode::METHOD_NOT_ALLOWED.into_response();
    }
    let path = uri.path().trim_start_matches('/');
    if path.starts_with("api/") {
        return StatusCode::NOT_FOUND.into_response();
    }
    let (name, file) = match Ui::get(path) {
        Some(f) if !path.is_empty() => (path, Some(f)),
        _ => ("index.html", Ui::get("index.html")),
    };
    let Some(file) = file else { return StatusCode::NOT_FOUND.into_response() };
    let cache = if name.starts_with("assets/") { "public, max-age=31536000, immutable" } else { "no-cache" };
    (
        [
            (header::CONTENT_TYPE, mime_guess::from_path(name).first_or_octet_stream().to_string()),
            (header::CACHE_CONTROL, cache.into()),
            (
                header::CONTENT_SECURITY_POLICY,
                format!("default-src 'self'; connect-src 'self' https://api.github.com/repos/SrihariPHS/Tandem/releases/latest http://*:{0} ws://*:{0}; img-src 'self' data: blob:; media-src 'self' blob:; style-src 'self' 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'", port()),
            ),
        ],
        file.data,
    )
        .into_response()
}

pub fn router(host: Arc<Host>) -> Router {
    let admin = Router::new()
        .route("/state", get(admin_state))
        .route("/do", post(admin_do))
        .route("/devices/{id}/permissions", patch(admin_permissions))
        .route_layer(middleware::from_fn_with_state(host.clone(), admin_only));
    Router::new()
        .route("/api/hello", get(hello))
        .route("/api/pair", post(pair))
        .route("/api/pair/wait", post(pair_wait))
        .route("/api/session", get(socket))
        .route("/api/devices", get(devices))
        .route("/api/links", post(compare))
        .route("/api/files", post(upload).layer(DefaultBodyLimit::disable()))
        .nest("/api/admin", admin)
        .fallback(page)
        .layer(middleware::from_fn_with_state(host.clone(), gate))
        .with_state(host)
}

/// Serves until dropped. Tailscale may start later, stop, or change address,
/// so its listeners follow it; loopback always works for setup.
pub async fn serve(host: Arc<Host>) -> Result<()> {
    let app = router(host.clone()).into_make_service_with_connect_info::<SocketAddr>();
    let keeping = host.clone();
    let local = TcpListener::bind((Ipv4Addr::LOCALHOST, port())).await?;
    let mut tasks = tokio::task::JoinSet::new();
    tasks.spawn(axum::serve(local, app.clone()).into_future());
    tasks.spawn(async move { links::keep(keeping).await; Ok(()) });
    let mut bound: HashMap<IpAddr, tokio::task::AbortHandle> = HashMap::new();
    loop {
        let status = tailnet::status().await;
        let addrs = status.as_ref().map(|s| s.addrs.clone()).unwrap_or_default();
        bound.retain(|ip, task| {
            let keep = addrs.contains(ip) && !task.is_finished();
            if !keep {
                task.abort();
            }
            keep
        });
        let mut settled = !addrs.is_empty();
        for ip in addrs.into_iter().filter(|ip| is_tailnet(*ip)) {
            if bound.contains_key(&ip) {
                continue;
            }
            match TcpListener::bind((ip, port())).await {
                Ok(l) => {
                    bound.insert(ip, tasks.spawn(axum::serve(l, app.clone()).into_future()));
                }
                Err(e) => {
                    tracing::warn!("cannot listen on the Tailscale address yet: {e}");
                    settled = false;
                }
            }
        }
        let changed = {
            let mut old = host.tailnet.status.lock();
            let summary = |s: &Option<Result<tailnet::Status, tailnet::Problem>>| s.as_ref().map(|s| s.as_ref().map(|s| s.addrs.clone()).map_err(|e| *e));
            let new = Some(status);
            let changed = summary(&old) != summary(&new);
            *old = new;
            changed
        };
        if changed {
            host.touch();
        }
        tokio::time::sleep(Duration::from_secs(if settled { 60 } else { 5 })).await;
    }
}


#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn websites_cannot_reach_in() {
        for bad in ["https://evil.example", "http://evil.example:48800", "null", "http://100.64.0.1", "http://100.64.0.1:80", "file://", "http://192.168.1.1:48800"] {
            assert!(!own_origin(bad), "{bad}");
        }
        for good in ["http://100.64.0.1:48800", "http://desk:48800", "http://desk.tail1.ts.net:48800", "http://localhost:48800", "http://[fd7a:115c:a1e0::1]:48800", "tandem://app"] {
            assert!(own_origin(good), "{good}");
        }
    }

    #[test]
    fn rebinding_names_are_not_served() {
        for (h, ok) in [("evil.example", false), ("100.64.0.1", true), ("8.8.8.8", false), ("desk", true), ("desk.t.ts.net", true), ("", false), ("ts.net.evil.com", false)] {
            assert_eq!(private_host(h), ok, "{h}");
        }
        assert_eq!(split_host("[::1]:48800"), ("::1".into(), Some(48800)));
        assert_eq!(split_host("fd7a::1"), ("fd7a::1".into(), None));
    }

    #[test]
    fn received_files_cannot_escape_or_overwrite() {
        assert_eq!(safe_file_name("../../etc/passwd"), "passwd");
        assert_eq!(safe_file_name(r"C:\x\..\a.txt"), "a.txt");
        assert_eq!(safe_file_name(".zshrc"), "zshrc");
        assert_eq!(safe_file_name(".."), "file");
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join("a.txt"), "").unwrap();
        assert_eq!(free_path(dir.path(), "a.txt").file_name().unwrap(), "a (2).txt");
    }
}
