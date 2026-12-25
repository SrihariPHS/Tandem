//! One connected device. A WebSocket carries setup, clipboard and terminals;
//! WebRTC carries the picture and input. Every action is checked against the
//! device's live permissions, so a change applies to a session already open.

use crate::{
    Host,
    input::{Event, Hands},
    screen::{self, Display, Limits, Pump},
    store::Permissions,
    terminal::{Output, Terminal},
};
use anyhow::{Context, Result};
use axum::extract::ws::{CloseFrame, Message, WebSocket};
use futures_util::{SinkExt, StreamExt};
use libwebrtc::{
    data_channel::DataChannel,
    ice_candidate::IceCandidate,
    peer_connection::{AnswerOptions, BitrateSettings, PeerConnection, PeerConnectionState},
    peer_connection_factory::{PeerConnectionFactory, RtcConfiguration, native::PeerConnectionFactoryExt},
    session_description::{SdpType, SessionDescription},
    stats::RtcStats,
    video_source::{VideoResolution, native::NativeVideoSource},
};
use parking_lot::{Mutex, RwLock};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::{
    collections::HashMap,
    net::IpAddr,
    sync::{Arc, Weak},
    time::Duration,
};
use tokio::sync::mpsc;
use tokio_util::task::AbortOnDropHandle;

#[derive(Debug, Deserialize)]
#[serde(tag = "t", rename_all = "camelCase", rename_all_fields = "camelCase")]
enum ClientMessage {
    /// Starts or restarts the picture. The viewer always makes the offer.
    View { sdp: String, display: Option<u32>, max_edge: Option<u32>, fps: Option<u32> },
    Ice { candidate: String, mid: String, line: i32 },
    /// The picture is hidden, so stop all capture and encoding.
    Hide,
    Display { id: u32 },
    Quality { max_edge: u32, fps: u32, kbps: Option<u32> },
    TermOpen { cols: u16, rows: u16 },
    TermAttach { id: u32, cols: u16, rows: u16 },
    TermDetach { id: u32 },
    TermSize { id: u32, cols: u16, rows: u16 },
    TermClose { id: u32 },
    ClipSet { text: String },
    ClipGet,
    Ping { n: f64 },
    /// How the stream is doing at this end, for measurements and support.
    Stats,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionInfo {
    pub id: String,
    pub grant: String,
    pub name: String,
    pub since: u64,
    pub viewing: bool,
}

pub struct Session {
    pub info: Mutex<SessionInfo>,
    pub stop: tokio_util::sync::CancellationToken,
}

const MAX_CLIPBOARD: usize = 1 << 20;
const TERMINAL_FRAME: u8 = 1;

fn factory() -> Arc<PeerConnectionFactory> {
    // Kept only while someone is watching: its threads cost memory when idle.
    static SHARED: Mutex<Weak<PeerConnectionFactory>> = Mutex::new(Weak::new());
    let mut shared = SHARED.lock();
    shared.upgrade().unwrap_or_else(|| {
        let f = Arc::new(PeerConnectionFactory::with_zero_playout_delay());
        *shared = Arc::downgrade(&f);
        f
    })
}

struct View {
    pc: PeerConnection,
    capture: Arc<Mutex<Option<screen::Capture>>>,
    /// Starts the capture, which can wait on a person choosing a screen.
    _opening: AbortOnDropHandle<()>,
    pump: Arc<Pump>,
    limits: Arc<Mutex<Limits>>,
    display: Arc<RwLock<Display>>,
    _pump_task: AbortOnDropHandle<()>,
    _factory: Arc<PeerConnectionFactory>,
    _awake: crate::awake::Awake,
}

impl Drop for View {
    fn drop(&mut self) {
        self.pump.leave();
        self.capture.lock().take();
        self.pc.close();
    }
}

enum Outgoing {
    Text(String),
    Terminal(u32, Vec<u8>),
}

struct Runner {
    host: Arc<Host>,
    session: Arc<Session>,
    grant: String,
    permissions: Arc<RwLock<Permissions>>,
    out: mpsc::Sender<Outgoing>,
    view: Option<View>,
    attached: HashMap<u32, AbortOnDropHandle<()>>,
    loopback: bool,
    /// What the viewer was last told about seeing and touching the screen.
    told: (bool, bool),
}

/// Keeps the first capture, unless the viewer switched display while it was starting.
fn first<T>(slot: &Mutex<Option<T>>, capture: T) {
    slot.lock().get_or_insert(capture);
}

/// Whether the system itself lets Tandem show the screen, and touch it.
fn allowed() -> (bool, bool) {
    (screen::allowed(), crate::input::allowed())
}

/// The address in an ICE candidate line, if it is a plain IP.
fn candidate_ip(candidate: &str) -> Option<IpAddr> {
    candidate.split_whitespace().nth(4)?.parse().ok()
}

fn reachable(candidate: &str, loopback: bool) -> bool {
    candidate_ip(candidate).is_some_and(|ip| crate::tailnet::is_tailnet(ip) || (loopback && ip.is_loopback()))
}

/// Removes every address outside the tailnet from a description.
fn scrub(sdp: &str, loopback: bool) -> String {
    sdp.split_inclusive('\n')
        .filter(|line| line.strip_prefix("a=candidate:").is_none_or(|c| reachable(c, loopback)))
        .collect()
}

impl Runner {
    fn say(&self, value: serde_json::Value) {
        // A viewer too slow to take control messages is dropped, not buffered for.
        if self.out.try_send(Outgoing::Text(value.to_string())).is_err() {
            self.session.stop.cancel();
        }
    }

    fn may(&self, pick: impl Fn(&Permissions) -> bool) -> bool {
        pick(&self.permissions.read())
    }

    fn state(&mut self) {
        self.told = allowed();
        let p = *self.permissions.read();
        self.say(json!({
            "t": "state",
            "permissions": p,
            "displays": if p.view { screen::displays() } else { vec![] },
            "terminals": if p.commands { self.host.terminals.list(&self.grant) } else { vec![] },
            "screenAllowed": self.told.0,
            "inputAllowed": self.told.1,
        }));
    }

    fn set_viewing(&self, on: bool) {
        self.session.info.lock().viewing = on;
        self.host.touch();
    }

    fn hide(&mut self) {
        if self.view.take().is_some() {
            self.set_viewing(false);
        }
    }

    async fn show(&mut self, sdp: String, display: Option<u32>, max_edge: u32, fps: u32) -> Result<()> {
        // ICE restart on a live view keeps the capture and the picture.
        if let Some(view) = &self.view
            && view.pc.connection_state() != PeerConnectionState::Closed
            && view.pc.current_remote_description().is_some_and(|d| fingerprint(&d.to_string()) == fingerprint(&sdp))
        {
            let answer = answer(&view.pc, &sdp, self.loopback).await?;
            self.say(json!({"t": "answer", "sdp": answer}));
            return Ok(());
        }
        self.hide();
        if !screen::allowed() {
            anyhow::bail!("Screen recording is switched off for Tandem on that device.");
        }
        let displays = screen::displays();
        let chosen = display
            .and_then(|id| displays.iter().find(|d| d.id == id))
            .or_else(|| displays.iter().find(|d| d.primary))
            .or(displays.first())
            .context("That computer has no display to show.")?
            .clone();
        let limits = Limits { max_edge: max_edge.clamp(320, 7680), fps: fps.clamp(5, 120) };

        let (w, h) = limits.fit(chosen.width, chosen.height);
        let source = NativeVideoSource::new(VideoResolution { width: w, height: h }, true);
        let pump = Pump::new(source.clone());
        let pump_task = AbortOnDropHandle::new(tokio::spawn(pump.clone().run()));

        // Starting capture and negotiating take similar time, so do both at once.
        let capture = {
            let (pump, id) = (pump.clone(), chosen.id);
            tokio::task::spawn_blocking(move || screen::start(id, limits, pump))
        };

        let factory = factory();
        let pc = factory.create_peer_connection(RtcConfiguration::default())?;
        // A low start: WebRTC probes upwards within a tenth of a second, while too
        // much at once clogs a weak mobile link before the first picture lands.
        let _ = pc.set_bitrate(BitrateSettings { min_bitrate_bps: Some(100_000), start_bitrate_bps: Some(2_000_000), max_bitrate_bps: Some(100_000_000) });
        let display = Arc::new(RwLock::new(chosen.clone()));
        self.wire(&pc, display.clone(), pump.clone());
        let track = factory.create_video_track("screen", source);
        pc.add_track(track.into(), &["tandem"])?;
        let sdp = answer(&pc, &sdp, self.loopback).await?;
        self.say(json!({"t": "answer", "sdp": sdp, "display": chosen.id, "waits": screen::asks()}));
        let (slot, limits) = (Arc::new(Mutex::new(None::<screen::Capture>)), Arc::new(Mutex::new(limits)));
        // Never awaited here: the viewer must still get answers while someone chooses.
        let opening = {
            let (slot, limits, out, pc) = (slot.clone(), limits.clone(), self.out.clone(), pc.clone());
            tokio::spawn(async move {
                let failed = match capture.await {
                    Ok(Ok(c)) => {
                        c.set_limits(*limits.lock());
                        first(&slot, c);
                        let _ = out.send(Outgoing::Text(json!({"t": "picture"}).to_string())).await;
                        return;
                    }
                    Ok(Err(e)) => e.to_string(),
                    Err(e) => e.to_string(),
                };
                if slot.lock().is_some() {
                    return; // the display switched to is showing
                }
                if screen::asks() {
                    // Trying again would ask that person again, so leave it to the viewer.
                    let _ = out.send(Outgoing::Text(json!({"t": "noPicture"}).to_string())).await;
                } else {
                    let _ = out.send(Outgoing::Text(json!({"t": "error", "message": failed}).to_string())).await;
                    pc.close();
                }
            })
        };
        self.view = Some(View {
            pc,
            capture: slot,
            _opening: AbortOnDropHandle::new(opening),
            pump,
            limits,
            display,
            _pump_task: pump_task,
            _factory: factory,
            _awake: crate::awake::Awake::new(),
        });
        self.set_viewing(true);
        Ok(())
    }

    fn wire(&self, pc: &PeerConnection, display: Arc<RwLock<Display>>, pump: Arc<Pump>) {
        let (out, loopback) = (self.out.clone(), self.loopback);
        pc.on_ice_candidate(Some(Box::new(move |c| {
            if reachable(&c.candidate(), loopback) {
                let m = json!({"t": "ice", "candidate": c.candidate(), "mid": c.sdp_mid(), "line": c.sdp_mline_index()});
                let _ = out.try_send(Outgoing::Text(m.to_string()));
            }
        })));
        let hands = Arc::new(Mutex::new(Hands::default()));
        let permissions = self.permissions.clone();
        let stop = self.session.stop.clone();
        // Channels must be held or they close.
        let channels: Mutex<Vec<DataChannel>> = Mutex::default();
        pc.on_data_channel(Some(Box::new(move |channel| {
            let (hands, permissions, display, stop, pump) = (hands.clone(), permissions.clone(), display.clone(), stop.clone(), pump.clone());
            let mut newest = 0u64;
            channel.on_message(Some(Box::new(move |m| {
                #[derive(Deserialize)]
                struct Envelope {
                    /// Orders pointer moves, which may arrive late or not at all.
                    #[serde(default)]
                    n: u64,
                    #[serde(flatten)]
                    event: Event,
                }
                if stop.is_cancelled() || !permissions.read().control {
                    hands.lock().release_all();
                    return;
                }
                let Ok(e) = serde_json::from_slice::<Envelope>(m.data) else { return };
                if e.n != 0 {
                    if e.n <= newest {
                        return;
                    }
                    newest = e.n;
                }
                pump.touched();
                let display = display.read().clone();
                hands.lock().apply(e.event, &display);
            })));
            channels.lock().push(channel);
        })));
    }

    fn attach(&mut self, terminal: Arc<Terminal>) {
        let (out, id) = (self.out.clone(), terminal.id);
        let task = tokio::spawn(async move {
            let (mut history, mut live) = terminal.attach();
            loop {
                // An empty frame tells the viewer to clear before a replay.
                if out.send(Outgoing::Terminal(id, vec![])).await.is_err() || out.send(Outgoing::Terminal(id, history)).await.is_err() {
                    return;
                }
                loop {
                    match live.recv().await {
                        Ok(Output::Data(d)) => {
                            if out.send(Outgoing::Terminal(id, d.to_vec())).await.is_err() {
                                return;
                            }
                        }
                        Ok(Output::Exit) => {
                            let _ = out.send(Outgoing::Text(json!({"t": "termExit", "id": id}).to_string())).await;
                            return;
                        }
                        // Too much output for this connection: skip to the present.
                        Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => break,
                        Err(_) => return,
                    }
                }
                (history, live) = terminal.attach();
            }
        });
        self.attached.insert(id, AbortOnDropHandle::new(task));
    }

    fn terminal(&self, id: u32) -> Option<Arc<Terminal>> {
        self.may(|p| p.commands).then(|| self.host.terminals.get(&self.grant, id)).flatten()
    }

    async fn handle(&mut self, message: ClientMessage) -> Result<()> {
        use ClientMessage::*;
        let denied = |what: &str| anyhow::anyhow!("{what} is not allowed for this device. Change it in Tandem on the other device.");
        match message {
            View { sdp, display, max_edge, fps } => {
                if !self.may(|p| p.view) {
                    return Err(denied("Viewing"));
                }
                self.show(sdp, display, max_edge.unwrap_or(1920), fps.unwrap_or(60)).await?;
            }
            Ice { candidate, mid, line } => {
                if let Some(v) = &self.view
                    && reachable(&candidate, self.loopback)
                    && let Ok(c) = IceCandidate::parse(&mid, line, &candidate)
                {
                    let _ = v.pc.add_ice_candidate(c).await;
                }
            }
            Hide => self.hide(),
            Display { id } => {
                let next = screen::displays().into_iter().find(|d| d.id == id).context("That display is no longer connected")?;
                if let Some(v) = &self.view {
                    let (limits, pump) = (*v.limits.lock(), v.pump.clone());
                    let capture = tokio::task::spawn_blocking(move || screen::start(id, limits, pump)).await??;
                    *v.capture.lock() = Some(capture);
                    *v.display.write() = next;
                    self.say(json!({"t": "display", "id": id}));
                }
            }
            Quality { max_edge, fps, kbps } => {
                if let Some(v) = &self.view {
                    let limits = Limits { max_edge: max_edge.clamp(320, 7680), fps: fps.clamp(5, 120) };
                    *v.limits.lock() = limits;
                    if let Some(c) = v.capture.lock().as_ref() {
                        c.set_limits(limits);
                    }
                    for sender in v.pc.senders() {
                        let mut p = sender.parameters();
                        for e in &mut p.encodings {
                            e.max_bitrate = Some(kbps.unwrap_or(20_000).clamp(100, 100_000) as u64 * 1000);
                            e.max_framerate = Some(limits.fps as f64);
                        }
                        let _ = sender.set_parameters(p);
                    }
                }
            }
            TermOpen { cols, rows } => {
                if !self.may(|p| p.commands) {
                    return Err(denied("Running commands"));
                }
                let t = self.host.terminals.open(&self.grant, cols, rows)?;
                self.say(json!({"t": "termOpen", "id": t.id}));
                self.attach(t);
            }
            TermAttach { id, cols, rows } => match self.terminal(id) {
                Some(t) => {
                    t.resize(cols, rows);
                    self.attach(t);
                }
                None => self.say(json!({"t": "termExit", "id": id})),
            },
            TermDetach { id } => {
                self.attached.remove(&id);
            }
            TermSize { id, cols, rows } => {
                if let Some(t) = self.terminal(id) {
                    t.resize(cols, rows);
                }
            }
            TermClose { id } => {
                if let Some(t) = self.terminal(id) {
                    t.kill();
                }
            }
            ClipSet { text } => {
                if !self.may(|p| p.clipboard) {
                    return Err(denied("Clipboard sharing"));
                }
                if text.len() > MAX_CLIPBOARD {
                    anyhow::bail!("That is too much text for the clipboard. Send it as a file.");
                }
                crate::clipboard::set(text).await?;
                self.say(json!({"t": "clipSaved"}));
            }
            ClipGet => {
                if !self.may(|p| p.clipboard) {
                    return Err(denied("Clipboard sharing"));
                }
                let text = crate::clipboard::get().await?;
                if text.len() > MAX_CLIPBOARD {
                    anyhow::bail!("The clipboard holds too much text to send.");
                }
                self.say(json!({"t": "clip", "text": text}));
            }
            Stats => {
                if let Some(v) = &self.view {
                    let mut report = json!({"t": "stats", "drawn": v.pump.drawn(), "accepted": v.pump.accepted()});
                    for stat in v.pc.get_stats().await? {
                        match stat {
                            RtcStats::OutboundRtp(o) => {
                                let o = o.outbound;
                                report["encoder"] = json!(o.encoder_implementation);
                                report["hardware"] = json!(o.power_efficient_encoder);
                                report["encoded"] = json!(o.frames_encoded);
                                report["encodeSeconds"] = json!(o.total_encode_time);
                                report["keyFrames"] = json!(o.key_frames_encoded);
                                report["qpSum"] = json!(o.qp_sum);
                                report["targetKbps"] = json!((o.target_bitrate / 1000.0).round());
                                report["limitedBy"] = json!(format!("{:?}", o.quality_limitation_reason));
                            }
                            RtcStats::MediaSource(m) => report["sourceFrames"] = json!(m.video.frames),
                            _ => {}
                        }
                    }
                    self.say(report);
                }
            }
            Ping { n } => {
                self.say(json!({"t": "pong", "n": n}));
                self.recheck();
            }
        }
        Ok(())
    }

    /// Computers do not say when their owner changes a system permission, so look now and then.
    fn recheck(&mut self) {
        if self.told != allowed() {
            self.state();
        }
    }

    /// Someone changed what this device may do. Returns false when it may do nothing.
    fn permissions_changed(&mut self) -> bool {
        let Some(grant) = self.host.store.grant(&self.grant).filter(|_| self.host.store.enabled()) else { return false };
        if *self.permissions.read() == grant.permissions {
            self.recheck();
        } else {
            *self.permissions.write() = grant.permissions;
            if !grant.permissions.view {
                self.hide();
            }
            if !grant.permissions.commands {
                self.attached.clear();
                self.host.terminals.kill_all(&self.grant);
            }
            self.state();
        }
        true
    }
}

fn fingerprint(sdp: &str) -> Option<&str> {
    sdp.lines().find_map(|l| l.strip_prefix("a=fingerprint:"))
}

/// Browsers claim H.264 level 3.1 (720p) out of habit, which makes hardware
/// encoders refuse a full-size screen and WebRTC fall back to slow software.
/// Every decoder we meet handles 5.2. Any that plays High plays Constrained
/// High, which is what hardware encoders here offer.
fn realistic_h264(sdp: &str) -> String {
    const KEY: &str = "profile-level-id=";
    sdp.split_inclusive('\n')
        .map(|line| match line.find(KEY).map(|i| i + KEY.len()) {
            Some(i) if line.get(i..i + 6).is_some_and(|v| v.ends_with("1f")) => {
                let profile = if &line[i..i + 4] == "6400" { "640c" } else { &line[i..i + 4] };
                format!("{}{profile}34{}", &line[..i], &line[i + 6..])
            }
            _ => line.into(),
        })
        .collect()
}

async fn answer(pc: &PeerConnection, offer: &str, loopback: bool) -> Result<String> {
    let offer = SessionDescription::parse(&prefer_h264(&realistic_h264(&scrub(offer, loopback)), encodes_h264()), SdpType::Offer).context("The viewer sent an unreadable offer")?;
    pc.set_remote_description(offer).await?;
    let answer = pc.create_answer(AnswerOptions::default()).await?;
    pc.set_local_description(answer.clone()).await?;
    Ok(scrub(&answer.to_string(), loopback))
}

/// WebRTC offers H.264 on every Android phone, including the few that lack a
/// chip for it, and then sends nothing.
fn encodes_h264() -> bool {
    #[cfg(target_os = "android")]
    return crate::phone::phone().is_some_and(|p| p.encodes_h264());
    #[cfg(not(target_os = "android"))]
    true
}

/// Puts H.264 first in the viewer's offer, best profile leading. Every phone
/// decodes it in hardware, which is what saves its battery, but the sender
/// follows the offer's order and browsers list software VP8 first.
fn prefer_h264(sdp: &str, encodes: bool) -> String {
    let rank = |payload: &str| {
        let is_h264 = sdp.lines().any(|l| l.strip_prefix("a=rtpmap:").and_then(|l| l.strip_prefix(payload)).is_some_and(|l| l.starts_with(" H264/")));
        let settings = sdp.lines().find_map(|l| l.strip_prefix("a=fmtp:")?.strip_prefix(payload)?.strip_prefix(' ')).unwrap_or_default();
        match (is_h264 && settings.contains("packetization-mode=1"), settings) {
            _ if is_h264 && !encodes => 3,
            (true, s) if s.contains("profile-level-id=640c") => 0,
            (true, s) if s.contains("profile-level-id=42e0") => 1,
            _ => 2,
        }
    };
    sdp.split_inclusive('\n')
        .map(|line| {
            let Some(rest) = line.strip_prefix("m=video ") else { return line.into() };
            let mut parts = rest.trim_end().split(' ');
            let head: Vec<&str> = parts.by_ref().take(2).collect();
            let mut payloads: Vec<&str> = parts.collect();
            payloads.sort_by_key(|p| rank(p));
            format!("m=video {} {}\r\n", head.join(" "), payloads.join(" "))
        })
        .collect()
}

/// Runs an authorised connection until either side ends it.
pub async fn run(host: Arc<Host>, socket: WebSocket, grant: crate::store::Grant, loopback: bool) {
    let (mut sink, mut stream) = socket.split();
    let (out, mut outgoing) = mpsc::channel::<Outgoing>(256);
    let session = Arc::new(Session {
        info: Mutex::new(SessionInfo {
            id: crate::store::random_hex(8),
            grant: grant.id.clone(),
            name: grant.name.clone(),
            since: crate::store::now(),
            viewing: false,
        }),
        stop: tokio_util::sync::CancellationToken::new(),
    });
    let mut changes = host.changes();
    host.add_session(session.clone());
    host.store.seen(&grant.id);

    let writer = tokio::spawn(async move {
        while let Some(m) = outgoing.recv().await {
            let message = match m {
                Outgoing::Text(t) => Message::Text(t.into()),
                Outgoing::Terminal(id, data) => {
                    let mut frame = Vec::with_capacity(5 + data.len());
                    frame.push(TERMINAL_FRAME);
                    frame.extend(id.to_be_bytes());
                    frame.extend(data);
                    Message::Binary(frame.into())
                }
            };
            // A dead link must not hold the session open.
            if !matches!(tokio::time::timeout(Duration::from_secs(15), sink.send(message)).await, Ok(Ok(()))) {
                break;
            }
        }
        sink
    });

    let mut runner = Runner {
        host: host.clone(),
        session: session.clone(),
        grant: grant.id.clone(),
        permissions: Arc::new(RwLock::new(grant.permissions)),
        out,
        view: None,
        attached: HashMap::new(),
        loopback,
        told: (false, false),
    };
    runner.say(json!({"t": "hello", "id": host.store.id(), "name": host.store.name(), "os": std::env::consts::OS}));
    runner.state();

    let reason = loop {
        tokio::select! {
            _ = session.stop.cancelled() => break "stopped",
            _ = changes.changed() => if !runner.permissions_changed() { break "revoked" },
            // The viewer pings every 5 seconds while open; silence means it is gone.
            message = tokio::time::timeout(Duration::from_secs(35), stream.next()) => match message {
                Ok(Some(Ok(Message::Text(t)))) => match serde_json::from_str::<ClientMessage>(&t) {
                    Ok(m) => if let Err(e) = runner.handle(m).await { runner.say(json!({"t": "error", "message": e.to_string()})) },
                    Err(e) => tracing::debug!("ignored a message: {e}"),
                },
                Ok(Some(Ok(Message::Binary(b)))) => {
                    if let [TERMINAL_FRAME, a, b1, c, d, data @ ..] = &b[..]
                        && let Some(t) = runner.terminal(u32::from_be_bytes([*a, *b1, *c, *d]))
                    {
                        let _ = t.write(data);
                    }
                }
                Ok(Some(Ok(Message::Close(_)))) | Ok(Some(Err(_))) | Ok(None) | Err(_) => break "",
                Ok(Some(Ok(_))) => {}
            },
        }
    };
    session.stop.cancel();
    host.remove_session(&session);
    drop(runner); // Stops capture, releases held keys and closes the channel.
    if let Ok(Ok(mut sink)) = tokio::time::timeout(Duration::from_secs(2), writer).await
        && !reason.is_empty()
    {
        let _ = sink.send(Message::Close(Some(CloseFrame { code: 4001, reason: reason.into() }))).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_slow_first_capture_does_not_undo_a_display_switch() {
        let slot = Mutex::new(None);
        first(&slot, "main display");
        assert_eq!(*slot.lock(), Some("main display"));
        *slot.lock() = Some("the one switched to");
        first(&slot, "main display");
        assert_eq!(*slot.lock(), Some("the one switched to"));
    }

    #[test]
    fn a_habitual_720p_limit_is_lifted() {
        let line = "a=fmtp:1 packetization-mode=1;profile-level-id=64001f\r\na=fmtp:2 profile-level-id=42e028\r\n";
        assert_eq!(realistic_h264(line), "a=fmtp:1 packetization-mode=1;profile-level-id=640c34\r\na=fmtp:2 profile-level-id=42e028\r\n");
    }

    #[test]
    fn hardware_video_goes_first() {
        let offer = "m=audio 9 X 1 2\r\nm=video 9 UDP 96 102 108 118\r\na=rtpmap:96 VP8/90000\r\na=rtpmap:102 H264/90000\r\na=fmtp:102 packetization-mode=0;profile-level-id=42e034\r\na=rtpmap:108 H264/90000\r\na=fmtp:108 packetization-mode=1;profile-level-id=42e034\r\na=rtpmap:118 H264/90000\r\na=fmtp:118 packetization-mode=1;profile-level-id=640c34\r\n";
        let out = prefer_h264(offer, true);
        assert!(out.starts_with("m=audio 9 X 1 2\r\nm=video 9 UDP 118 108 96 102\r\n"), "{out}");
        // A phone that cannot make it falls back to what it can.
        assert!(prefer_h264(offer, false).contains("m=video 9 UDP 96 102 108 118\r\n"));
    }

    #[test]
    fn only_tailnet_addresses_are_offered_or_used() {
        let sdp = "v=0\r\na=candidate:1 1 udp 1 192.168.1.4 50000 typ host\r\na=candidate:2 1 udp 1 100.64.0.9 50000 typ host\r\na=candidate:3 1 udp 1 127.0.0.1 5 typ host\r\na=mid:0\r\n";
        let clean = scrub(sdp, false);
        assert!(clean.contains("100.64.0.9") && clean.contains("a=mid:0"));
        assert!(!clean.contains("192.168.1.4") && !clean.contains("127.0.0.1"));
        assert!(scrub(sdp, true).contains("127.0.0.1"));
        assert!(!reachable("candidate:1 1 udp 1 abc.local 5 typ host", false));
    }
}
