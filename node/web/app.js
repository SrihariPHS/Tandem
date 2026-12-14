"use strict";

const $ = (s) => document.querySelector(s);
const MSG = { key: 0x01, delta: 0x02, move: 0x20, down: 0x21, up: 0x22, scroll: 0x23, keyDown: 0x24, keyUp: 0x25, keyframe: 0x28, text: 0x30, nav: 0x31 };
const screens = ["login", "home", "viewer"];
let info = null;
let pollTimer = 0;
let lastDevices = "";

function show(name) {
  for (const s of screens) $("#" + s).hidden = s !== name;
  document.body.dataset.screen = name;
}

function toast(text) {
  const t = $("#toast");
  t.textContent = text;
  t.classList.add("show");
  clearTimeout(toast.timer);
  toast.timer = setTimeout(() => t.classList.remove("show"), 2600);
}

async function api(path, opts = {}) {
  const r = await fetch(path, { credentials: "same-origin", ...opts });
  if (r.status === 401) throw Object.assign(new Error("auth"), { auth: true });
  if (!r.ok) throw new Error((await r.text()) || r.statusText);
  return r.status === 204 ? null : r.json();
}

/* ---------- Boot and login ---------- */

async function boot() {
  const k = new URLSearchParams(location.hash.slice(1)).get("k");
  if (k) {
    history.replaceState(null, "", location.pathname);
    await login(k, true);
  }
  try {
    info = await api("/api/info");
    goHome();
  } catch (e) {
    if (e.auth) show("login");
    else toast("This device is not answering.");
  }
}

async function login(key, quiet) {
  const r = await fetch("/api/login", { method: "POST", body: JSON.stringify({ key }), headers: { "Content-Type": "application/json" } });
  if (!r.ok && !quiet) throw new Error(await r.text());
}

$("#login-form").addEventListener("submit", async (e) => {
  e.preventDefault();
  const btn = e.submitter;
  btn.disabled = true;
  $("#login-error").textContent = "";
  try {
    await login($("#key").value.trim());
    info = await api("/api/info");
    goHome();
  } catch (err) {
    $("#login-error").textContent = err.message.trim() || "That key does not match.";
  } finally {
    btn.disabled = false;
  }
});

/* ---------- Home ---------- */

const GLYPHS = {
  mac: '<svg viewBox="0 0 24 24"><rect x="3.5" y="5" width="17" height="11" rx="2"/><path d="M2 19h20"/></svg>',
  linux: '<svg viewBox="0 0 24 24"><rect x="3" y="4.5" width="18" height="15" rx="2.5"/><path d="M7 10l3 2.5L7 15M12.5 15H17"/></svg>',
  windows: '<svg viewBox="0 0 24 24"><path d="M4 5.5l7-1v7H4zM13 4.2l7-1V11.5h-7zM4 13.5h7v6.5l-7-1zM13 13.5h7v7.3l-7-1z"/></svg>',
  android: '<svg viewBox="0 0 24 24"><rect x="6.5" y="2.5" width="11" height="19" rx="2.6"/><path d="M10.5 18.5h3"/></svg>',
};
const OS_LABEL = { mac: "Mac", linux: "Linux", windows: "Windows", android: "Android" };

function goHome() {
  show("home");
  $("#grid").innerHTML = '<div class="skeleton"></div>'.repeat(3);
  lastDevices = "";
  refresh();
  clearInterval(pollTimer);
  pollTimer = setInterval(() => document.visibilityState === "visible" && !$("#home").hidden && refresh(), 4000);
}

let refreshing = false;
async function refresh() {
  if (refreshing || $("#home").hidden) return;
  refreshing = true;
  let devices;
  try {
    devices = await api("/api/devices", { signal: AbortSignal.timeout(6500) });
    devices.sort((a, b) => a.id.localeCompare(b.id));
    if ($("#home").hidden) return;
  } catch (e) {
    if ($("#home").hidden) return;
    if (e.auth) return show("login");
    $("#sub").textContent = "Can’t reach Tandem. Checking again automatically…";
    $(".home-main").inert = true;
    lastDevices = "";
    return;
  } finally {
    refreshing = false;
  }
  $(".home-main").inert = false;
  const json = JSON.stringify(devices);
  if (json === lastDevices) {
    remember(devices);
    return;
  }
  lastDevices = json;
  render(devices);
}

function order(d) {
  return (d.offline ? 20 : 0) + (d.status ? 10 : 0) + (d.kind === "phone" ? 0 : 1) + (d.self ? 2 : 0);
}

/* Devices you have seen stay listed while they are away, so a sleeping
   computer reads as "Offline" instead of vanishing. Kept for two weeks. */
const MEMORY_DAYS = 14;
function remember(devices) {
  const seen = JSON.parse(localStorage.getItem("tandem.seen") || "{}");
  const now = Date.now();
  for (const d of devices) {
    if (!d.status) seen[d.id] = { id: d.id, name: d.name, kind: d.kind, os: d.os, via: d.via, last: now };
  }
  const present = new Set(devices.map((d) => d.id));
  const away = [];
  for (const [id, d] of Object.entries(seen)) {
    if (now - d.last > MEMORY_DAYS * 864e5) { delete seen[id]; localStorage.removeItem("tandem.thumb." + id); continue; }
    if (!present.has(id)) away.push({ ...d, offline: true });
  }
  localStorage.setItem("tandem.seen", JSON.stringify(seen));
  return devices.concat(away);
}

function forget(id) {
  const seen = JSON.parse(localStorage.getItem("tandem.seen") || "{}");
  delete seen[id];
  localStorage.setItem("tandem.seen", JSON.stringify(seen));
  localStorage.removeItem("tandem.thumb." + id);
  lastDevices = "";
  refresh();
}

function ago(t) {
  const m = Math.round((Date.now() - t) / 60000);
  if (m < 1) return "just now";
  if (m < 60) return m + " min ago";
  const h = Math.round(m / 60);
  return h < 24 ? h + " h ago" : Math.round(h / 24) + " d ago";
}

let selectedID;
function render(list) {
  const grid = $("#grid");
  const viewingHere = ["localhost", "127.0.0.1", "[::1]"].includes(location.hostname);
  const devices = remember(list);
  devices.sort((a, b) => order(a) - order(b) || a.name.localeCompare(b.name));
  const focus = $("#focus");
  const restoreOpen = focus.contains(document.activeElement);
  const lastFocused = grid.contains(document.activeElement) ? document.activeElement : null;
  grid.replaceChildren();
  focus.replaceChildren();
  selectedID = devices.find(d => d.id === selectedID)?.id ?? devices[0]?.id;
  if (!devices.length) {
    focus.innerHTML = '<img alt="" src="pair.png">';
    grid.innerHTML = '<button class="primary" type="button">Connect a device</button>';
    grid.firstChild.onclick = () => $("#add-open").click();
  }
  devices.forEach((d) => {
    const card = document.createElement("button");
    const row = document.createElement("div");
    row.className = "device-row";
    card.className = "device";
    card.dataset.id = d.id;
    card.setAttribute("aria-pressed",String(selectedID === d.id));
    const selfHere = d.self && d.kind === "screen" && viewingHere;
    const unavailable = !!d.status || selfHere || d.offline;
    const kind = d.kind === "phone" ? `${OS_LABEL.android} · via ${esc(d.via || "this computer")}` : `${OS_LABEL[d.os] || esc(d.os)}`;
    const meta = d.offline ? `Offline · seen ${ago(d.last)}` : d.self ? `${kind} · This computer` : kind;
    const state = d.offline ? '<span class="dot off"></span>' : d.status ? '<span class="dot warn"></span>' : selfHere ? '<span class="dot off"></span>' : '<span class="dot"></span>';
    const art = d.kind === "phone" ? "phone.png" : "laptop.png";
    const note = d.status ? esc(d.status) : selfHere ? "You are using this computer. Open Tandem on another device to see it."
      : d.offline ? (d.kind === "phone" ? "Plug it into a computer running Tandem." : "Wake it or check it is on this network.") : "";
    card.innerHTML = `<span class="symbol">${GLYPHS[d.os] || GLYPHS.linux}</span>
      <span class="body"><bdi class="name">${esc(d.name)}</bdi>
      <span class="meta">${state}${d.status ? "Unavailable · " : ""}${meta}</span></span>`;
    const select = () => {
      selectedID = d.id;
      for (const item of grid.querySelectorAll(".device")) item.setAttribute("aria-pressed",String(item === card));
      const thumb = localStorage.getItem("tandem.thumb." + d.id);
      const saved = thumb?.startsWith("data:image/jpeg;base64,");
      focus.innerHTML = `<div class="object"><img alt=""></div>
        <h2><bdi>${esc(d.name)}</bdi></h2>
        <p>${note || (saved ? "Last screen preview" : meta)}</p>`;
      const img = focus.querySelector("img");
      img.classList.toggle("saved",!!saved);
      img.src = saved ? thumb : art;
      if (!unavailable) {
        const open = document.createElement("button");
        open.className = "primary";
        open.textContent = d.kind === "phone" ? "Mirror phone" : "View screen";
        open.onclick = () => openViewer(d);
        focus.append(open);
      }
    };
    card.onclick = select;
    row.append(card);
    if (selectedID === d.id) select();
    if (!unavailable) {
      const open = document.createElement("button");
      open.className = "icon quick";
      open.setAttribute("aria-label","Open " + d.name);
      open.innerHTML = '<svg viewBox="0 0 24 24"><path d="M5 19 19 5M6 5h13v13"/></svg>';
      open.onclick = () => openViewer(d);
      row.append(open);
    }
    const removable = d.manual || d.offline;
    if (removable) {
      const rm = document.createElement("button");
      rm.className = "remove";
      rm.textContent = d.offline ? "Forget" : "Remove";
      rm.setAttribute("aria-label",rm.textContent + " " + d.name);
      rm.addEventListener("click", async (e) => {
        e.stopPropagation();
        if (d.offline) return forget(d.id);
        try {
          await api("/api/peers?addr=" + encodeURIComponent(d.manual), { method: "DELETE" });
          forget(d.id);
        } catch { toast("Couldn’t remove the device. Try again."); }
      });
      row.append(rm);
    }
    grid.append(row);
    if (lastFocused?.dataset.id === d.id) card.focus({preventScroll:true});
  });
  if (restoreOpen) (focus.querySelector("button") || grid.querySelector("[aria-pressed=true]"))?.focus({preventScroll:true});
  const count = devices.filter((d) => !d.status && !d.offline && !(viewingHere && d.self && d.kind === "screen")).length;
  $("#sub").textContent = count ? `${count} ${count === 1 ? "device" : "devices"} available to open` : "No remote devices available. Add one or wake a paired computer.";
  $("#hint").textContent = info && info.phoneSetup && !devices.some((d) => d.kind === "phone") ? info.phoneSetup : "";
}

function esc(s) {
  return String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
}

/* ---------- Add device ---------- */

$("#add-open").addEventListener("click", async () => {
  $("#add").showModal();
  $("#address-error").textContent = "";
  try {
    const c = await api("/api/install");
    $("#cmd-unix").textContent = c.available ? c.unix : "Open Tandem on your Mac to get installers.";
    $("#cmd-windows").textContent = c.available ? c.windows : "Open Tandem on your Mac to get installers.";
    $("#cmd-phone").textContent = c.phone;
    $("#phone-qr").src = "/api/phone-qr.png?" + Date.now();
  } catch {}
});
document.querySelectorAll(".tab").forEach((t) => t.addEventListener("click", () => {
  document.querySelectorAll(".tab").forEach((o) => o.setAttribute("aria-selected", String(o === t)));
  document.querySelectorAll(".tab-panel").forEach((p) => (p.hidden = p.dataset.panel !== t.dataset.tab));
}));
document.querySelectorAll("[data-copy]").forEach((b) => b.addEventListener("click", async () => {
  try {
    await navigator.clipboard.writeText($("#" + b.dataset.copy).textContent);
    b.textContent = "Copied";
    setTimeout(() => (b.textContent = "Copy"), 1400);
  } catch {
    toast("Select the text and copy it");
  }
}));
$("#add-save").addEventListener("click", async () => {
  const addr = $("#add-addr").value.trim();
  if (!addr) return $("#add-addr").focus();
  $("#address-error").textContent = "";
  $("#add-save").disabled = true;
  try {
    await api("/api/peers", { method: "POST", body: JSON.stringify({ addr, direct: !$("#legacy").checked }), headers: { "Content-Type": "application/json" } });
    $("#add-addr").value = "";
    $("#legacy").checked = false;
    $("#add").close();
    toast("Added " + addr);
    refresh();
  } catch (e) {
    $("#address-error").textContent = e.message;
  } finally {
    $("#add-save").disabled = false;
  }
});

/* ---------- Viewer ---------- */

const viewer = {
  ws: null, device: null, kind: "screen", decoder: null, mse: null, w: 0, h: 0, gotKey: false,
  retries: 0, closing: false, wake: null, el: null,
};

function openViewer(device) {
  clearInterval(pollTimer);
  selectedID = device.id;
  viewer.device = device;
  viewer.retries = 0;
  viewer.closing = false;
  $("#title").textContent = device.name;
  $("#viewer").classList.toggle("phone", device.kind === "phone");
  $("#phone-keys").hidden = device.kind !== "phone";
  resetZoom(false);
  show("viewer");
  connect();
  navigator.wakeLock?.request("screen").then((l) => (viewer.wake = l)).catch(() => {});
  showBar();
}

// A small picture of the last screen, shown on the device's card at home.
function saveThumb() {
  const el = viewer.el;
  if (!el || !viewer.device || !viewer.gotKey) return;
  const w = el.videoWidth || el.width, h = el.videoHeight || el.height;
  if (!w || !h) return;
  const c = document.createElement("canvas");
  c.width = 480;
  c.height = Math.round((480 * h) / w);
  try {
    c.getContext("2d").drawImage(el, 0, 0, c.width, c.height);
    localStorage.setItem("tandem.thumb." + viewer.device.id, c.toDataURL("image/jpeg", 0.62));
  } catch {} // storage full or frame unavailable: keep the old picture
}
setInterval(() => !$("#viewer").hidden && saveThumb(), 8000);

function closeViewer() {
  saveThumb();
  viewer.closing = true;
  teardown();
  viewer.wake?.release().catch(() => {});
  viewer.wake = null;
  if (document.fullscreenElement) document.exitFullscreen().catch(() => {});
  goHome();
}

function veil(text, failed) {
  const v = $("#veil");
  v.classList.remove("gone");
  v.classList.toggle("failed", !!failed);
  $("#veil-text").textContent = text;
  v.querySelector("button")?.remove();
  if (failed) {
    const b = document.createElement("button");
    b.className = "ghost";
    b.textContent = "Try again";
    b.addEventListener("click", () => { viewer.retries = 0; connect(); });
    v.append(b);
  }
  $("#live-dot").className = "dot off";
}

function resetInput() {
  touch.pts.clear();
  touch.mode = "";
  clearTimeout(touch.timer);
  moveQueued = null;
  releaseKeys();
}

function teardown() {
  resetInput();
  if (viewer.ws) { viewer.ws.onclose = null; viewer.ws.close(); }
  viewer.ws = null;
  try { viewer.decoder?.close(); } catch {}
  viewer.decoder = null;
  if (viewer.mse) { viewer.mse.stop(); viewer.mse = null; }
  viewer.gotKey = false;
  viewer.codec = "";
}

function connect() {
  teardown();
  veil(viewer.retries ? "Reconnecting…" : "Connecting…");
  const proto = location.protocol === "https:" ? "wss" : "ws";
  const ws = new WebSocket(`${proto}://${location.host}/ws/view?target=${encodeURIComponent(viewer.device.id)}`);
  ws.binaryType = "arraybuffer";
  viewer.ws = ws;
  let failure = "";
  const timeout = setTimeout(() => {
    if (viewer.ws === ws && !viewer.gotKey) ws.close();
  }, 12000);
  ws.onmessage = (e) => {
    if (viewer.ws !== ws) return;
    if (typeof e.data === "string") {
      const m = JSON.parse(e.data);
      if (m.t === "ready") {
        viewer.kind = m.kind;
        if (m.w) setSize(m.w, m.h);
      } else if (m.t === "error") failure = m.message;
      return;
    }
    frame(new Uint8Array(e.data));
    if (viewer.gotKey) clearTimeout(timeout);
  };
  ws.onclose = () => {
    clearTimeout(timeout);
    if (viewer.closing || viewer.ws !== ws) return;
    const interrupted = !failure || failure === "Disconnected" || failure === "The remote device disconnected." || failure === "That computer went offline.";
    if (interrupted && (viewer.gotKey || viewer.retries > 0) && viewer.retries < 5) {
      veil("Reconnecting…");
      viewer.retries++;
      setTimeout(() => viewer.ws === ws && connect(), Math.min(600 * 2 ** (viewer.retries - 1), 5000));
      return;
    }
    viewer.retries = 0;
    veil(failure || "Connection lost.", true);
  };
}

// ?mse forces the MediaSource path, which phones on plain http use.
const useWebCodecs = window.isSecureContext && "VideoDecoder" in window && !new URLSearchParams(location.search).has("mse");

function frame(d) {
  const type = d[0];
  const data = d.subarray(9);
  const key = type === MSG.key;
  if (!viewer.gotKey && !key) return;
  if (key) {
    const units = MP4.nals(data);
    const sps = units.find((n) => (n[0] & 31) === 7);
    const pps = units.find((n) => (n[0] & 31) === 8);
    if (sps && pps) {
      const codec = MP4.codec(sps);
      const size = MP4.spsSize(sps);
      const sig = codec + size.width + "x" + size.height;
      if (sig !== viewer.codec) {
        viewer.codec = sig;
        setSize(size.width, size.height);
        configure(codec, sps, pps, size);
      }
    }
    if (!viewer.codec) return;
    viewer.gotKey = true;
  }
  if (useWebCodecs) {
    if (!viewer.decoder || viewer.decoder.state !== "configured") return;
    if (viewer.decoder.decodeQueueSize > 3 && !key) {
      // Behind: a skipped delta breaks the ones after it, so wait for a clean keyframe.
      viewer.gotKey = false;
      if (Date.now() - (viewer.askedKey || 0) > 1000) { viewer.askedKey = Date.now(); send(MSG.keyframe); }
      return;
    }
    try {
      viewer.decoder.decode(new EncodedVideoChunk({ type: key ? "key" : "delta", timestamp: performance.now() * 1000, data }));
    } catch {
      recover();
    }
  } else {
    viewer.mse?.push(data, key);
  }
}

function recover() {
  viewer.gotKey = false;
  viewer.codec = "";
  send(MSG.keyframe);
}

function configure(codec, sps, pps, size) {
  const canvas = $("#canvas"), video = $("#video");
  if (useWebCodecs) {
    canvas.hidden = false; video.hidden = true;
    viewer.el = canvas;
    const ctx = canvas.getContext("2d", { alpha: false, desynchronized: true });
    try { viewer.decoder?.close(); } catch {}
    viewer.decoder = new VideoDecoder({
      output: (f) => {
        if (canvas.width !== f.displayWidth || canvas.height !== f.displayHeight) {
          canvas.width = f.displayWidth; canvas.height = f.displayHeight;
          setSize(f.displayWidth, f.displayHeight);
        }
        ctx.drawImage(f, 0, 0);
        f.close();
        live();
      },
      error: () => recover(),
    });
    viewer.decoder.configure({ codec, optimizeForLatency: true, hardwareAcceleration: "prefer-hardware" });
  } else {
    canvas.hidden = true; video.hidden = false;
    viewer.el = video;
    viewer.mse?.stop();
    viewer.mse = makeMSE(video, codec, sps, pps, size);
  }
}

function live() {
  if (!$("#veil").classList.contains("gone")) {
    $("#veil").classList.add("gone");
    $("#live-dot").className = "dot";
    viewer.retries = 0;
    viewer.el?.focus({ preventScroll: true });
  }
}

function makeMSE(video, codec, sps, pps, size) {
  const MS = window.ManagedMediaSource || window.MediaSource;
  if (!MS) {
    veil("This browser can't play the stream. Open Tandem with Chrome, Edge, Firefox or Safari.", true);
    return null;
  }
  const ms = new MS();
  video.disableRemotePlayback = true;
  video.src = URL.createObjectURL(ms);
  let sb = null, queue = [], seq = 1, t0 = 0, last = 0, stopped = false;
  const pump = () => {
    if (!sb || sb.updating || !queue.length || stopped) return;
    try { sb.appendBuffer(queue.shift()); } catch { queue = []; recover(); }
  };
  ms.addEventListener("sourceopen", () => {
    sb = ms.addSourceBuffer(`video/mp4; codecs="${codec}"`);
    sb.mode = "segments";
    sb.addEventListener("updateend", () => {
      const b = video.buffered;
      if (b.length) {
        const end = b.end(b.length - 1);
        if (end - video.currentTime > 0.35) video.currentTime = end - 0.04; // stay at the live edge
        // Trim old video now and then; the remove's own updateend then resumes pumping.
        if (b.start(0) < video.currentTime - 20) try { sb.remove(b.start(0), video.currentTime - 10); return; } catch {}
      }
      pump();
    });
    queue.unshift(MP4.init(sps, pps, size.width, size.height));
    pump();
  });
  video.addEventListener("playing", live, { once: true });
  return {
    push(data, key) {
      const now = performance.now();
      if (!t0) t0 = now;
      const dts = Math.round((now - t0) * 90);
      const dur = last ? Math.max(1, dts - last) : 3000;
      last = dts;
      const units = MP4.nals(data).filter((n) => { const t = n[0] & 31; return t !== 7 && t !== 8 && t !== 9; });
      queue.push(MP4.fragment(seq++, dts, dur, units, key));
      if (queue.length > 30) { queue = []; recover(); return; }
      pump();
      video.play().catch(() => {});
    },
    stop() { stopped = true; try { URL.revokeObjectURL(video.src); } catch {} video.removeAttribute("src"); video.load(); },
  };
}

function setSize(w, h) {
  viewer.w = w; viewer.h = h;
  fit();
}

function fit() {
  const el = viewer.el || $("#canvas");
  if (!viewer.w) return;
  const pad = viewer.kind === "phone" ? 24 : 0;
  const s = Math.min((innerWidth - pad) / viewer.w, (innerHeight - pad) / viewer.h);
  el.style.width = Math.floor(viewer.w * s) + "px";
  el.style.height = Math.floor(viewer.h * s) + "px";
  resetZoom(false);
}
addEventListener("resize", fit);

/* Pinch to zoom (touch on a computer): a desktop is tiny on a phone. Content
   stays under your fingers; zoom snaps back when released near 1×. */
const zoom = { s: 1, x: 0, y: 0 };
function applyZoom(animate) {
  const el = viewer.el;
  if (!el) return;
  const w = el.offsetWidth, h = el.offsetHeight;
  zoom.x = Math.min(0, Math.max(w - w * zoom.s, zoom.x));
  zoom.y = Math.min(0, Math.max(h - h * zoom.s, zoom.y));
  el.style.transition = animate ? "transform 240ms cubic-bezier(0.23, 1, 0.32, 1)" : "none";
  el.style.transformOrigin = "0 0";
  el.style.transform = zoom.s === 1 ? "" : `translate(${zoom.x}px, ${zoom.y}px) scale(${zoom.s})`;
}
function resetZoom(animate) {
  zoom.s = 1; zoom.x = 0; zoom.y = 0;
  applyZoom(animate);
}
function spread() {
  const [a, b] = [...touch.pts.values()];
  return Math.hypot(a.clientX - b.clientX, a.clientY - b.clientY) || 1;
}

function send(type, bytes = []) {
  const ws = viewer.ws;
  if (!ws || ws.readyState !== 1) return;
  const out = new Uint8Array(1 + bytes.length);
  out[0] = type;
  out.set(bytes, 1);
  ws.send(out);
}

function f32(...vals) {
  const b = new DataView(new ArrayBuffer(vals.length * 4));
  vals.forEach((v, i) => b.setFloat32(i * 4, v));
  return new Uint8Array(b.buffer);
}

function norm(e) {
  const r = (viewer.el || $("#canvas")).getBoundingClientRect();
  return [Math.min(1, Math.max(0, (e.clientX - r.left) / r.width)), Math.min(1, Math.max(0, (e.clientY - r.top) / r.height))];
}

function button(down, b, x, y, clicks = 1) {
  send(down ? MSG.down : MSG.up, [b, ...f32(x, y), clicks]);
}

/* Pointer input: mouse maps 1:1; touch on a phone is direct touch; touch on a
   computer is a trackpad-like model: tap clicks, drag drags, two fingers
   scroll, long press right-clicks. */
const touch = { pts: new Map(), mode: "", start: null, timer: 0, lastY: 0, lastX: 0, moved: false };
let moveQueued = null;
let clickState = { t: 0, x: 0, y: 0, n: 0 };

const stage = $("#stage");
stage.addEventListener("contextmenu", (e) => e.preventDefault());

stage.addEventListener("pointerdown", (e) => {
  if (!viewer.ws || !viewer.gotKey) return;
  try { stage.setPointerCapture(e.pointerId); } catch {}
  const [x, y] = norm(e);
  if (e.pointerType === "mouse" || viewer.kind === "phone") {
    if (e.pointerType !== "mouse" && touch.pts.size) return; // phone: one finger at a time
    touch.pts.set(e.pointerId, e);
    const b = e.pointerType === "mouse" ? [0, 2, 1][e.button] ?? 0 : 0;
    const near = Date.now() - clickState.t < 400 && Math.hypot(e.clientX - clickState.x, e.clientY - clickState.y) < 6;
    clickState = { t: Date.now(), x: e.clientX, y: e.clientY, n: near ? Math.min(3, clickState.n + 1) : 1 };
    send(MSG.move, f32(x, y));
    button(true, b, x, y, clickState.n);
    e.currentTarget.dataset.button = b;
    return;
  }
  touch.pts.set(e.pointerId, e);
  clearTimeout(touch.timer);
  if (touch.pts.size === 1) {
    touch.mode = "pending";
    touch.start = { x: e.clientX, y: e.clientY, nx: x, ny: y };
    touch.moved = false;
    touch.timer = setTimeout(() => {
      if (touch.mode === "pending" && !touch.moved) {
        touch.mode = "done";
        send(MSG.move, f32(x, y));
        button(true, 1, x, y); button(false, 1, x, y);
        navigator.vibrate?.(8);
      }
    }, 550);
  } else if (touch.mode === "scroll") {
    const c = centroid();
    touch.lastX = c.x; touch.lastY = c.y;
  } else if (touch.pts.size === 2) {
    if (touch.mode === "drag") button(false, 0, touch.start.nx, touch.start.ny);
    touch.mode = "scroll";
    const c = centroid();
    touch.lastX = c.x; touch.lastY = c.y;
    const r = viewer.el.getBoundingClientRect();
    touch.pinch = { d0: spread(), z0: { ...zoom }, c0: c, left: r.left - zoom.x, top: r.top - zoom.y };
  }
});

function centroid() {
  let x = 0, y = 0;
  for (const p of touch.pts.values()) { x += p.clientX; y += p.clientY; }
  return { x: x / touch.pts.size, y: y / touch.pts.size };
}

stage.addEventListener("pointermove", (e) => {
  if (e.pointerType === "mouse") showBar(e);
  if (!viewer.ws || !viewer.gotKey) return;
  const [x, y] = norm(e);
  if (e.pointerType === "mouse" || viewer.kind === "phone") {
    if (e.pointerType !== "mouse" && !touch.pts.has(e.pointerId)) return;
    queueMove(x, y);
    return;
  }
  if (!touch.pts.has(e.pointerId)) return;
  touch.pts.set(e.pointerId, e);
  if ((touch.mode === "scroll" || touch.mode === "zoom") && touch.pts.size >= 2 && touch.pinch) {
    const p = touch.pinch, c = centroid(), ratio = spread() / p.d0;
    if (touch.mode === "scroll" && Math.abs(ratio - 1) > 0.12) touch.mode = "zoom";
    if (touch.mode === "zoom") {
      const S = Math.min(5, Math.max(1, p.z0.s * ratio));
      const px = (p.c0.x - p.left - p.z0.x) / p.z0.s, py = (p.c0.y - p.top - p.z0.y) / p.z0.s;
      zoom.s = S;
      zoom.x = c.x - p.left - px * S;
      zoom.y = c.y - p.top - py * S;
      applyZoom(false);
      return;
    }
  }
  if (touch.mode === "scroll") {
    const c = centroid();
    const dx = c.x - touch.lastX, dy = c.y - touch.lastY;
    touch.lastX = c.x; touch.lastY = c.y;
    send(MSG.scroll, f32(dx * 1.6, dy * 1.6));
    return;
  }
  if (touch.mode === "pending" && Math.hypot(e.clientX - touch.start.x, e.clientY - touch.start.y) > 8) {
    touch.moved = true;
    touch.mode = "drag";
    clearTimeout(touch.timer);
    send(MSG.move, f32(touch.start.nx, touch.start.ny));
    button(true, 0, touch.start.nx, touch.start.ny);
  }
  if (touch.mode === "drag") queueMove(x, y);
});

function queueMove(x, y) {
  if (!moveQueued) requestAnimationFrame(() => { if (moveQueued) send(MSG.move, f32(...moveQueued)); moveQueued = null; });
  moveQueued = [x, y];
}

function pointerEnd(e) {
  if (!viewer.ws) return;
  const [x, y] = norm(e);
  if (e.pointerType === "mouse" || viewer.kind === "phone") {
    if (!touch.pts.delete(e.pointerId) && e.pointerType !== "mouse") return;
    if (moveQueued) { send(MSG.move, f32(...moveQueued)); moveQueued = null; }
    button(false, Number(e.currentTarget.dataset.button || 0), x, y, clickState.n);
    return;
  }
  touch.pts.delete(e.pointerId);
  clearTimeout(touch.timer);
  if (touch.pts.size) {
    const c = centroid(); // a lifted finger must not read as a scroll jump
    touch.lastX = c.x; touch.lastY = c.y;
    return;
  }
  if (touch.mode === "zoom" && zoom.s < 1.06) resetZoom(true);
  touch.pinch = null;
  if (touch.mode === "pending") {
    send(MSG.move, f32(touch.start.nx, touch.start.ny));
    button(true, 0, touch.start.nx, touch.start.ny);
    button(false, 0, touch.start.nx, touch.start.ny);
  } else if (touch.mode === "drag") {
    button(false, 0, x, y);
  }
  touch.mode = "";
}
stage.addEventListener("pointerup", pointerEnd);
stage.addEventListener("pointercancel", pointerEnd);
stage.addEventListener("lostpointercapture", (e) => { if (touch.pts.has(e.pointerId)) pointerEnd(e); });

let wheel = { x: 0, y: 0, queued: false };
stage.addEventListener("wheel", (e) => {
  e.preventDefault();
  if (!viewer.gotKey) return;
  // Hosts count 18 points per wheel notch; browsers report ~100 px for one.
  // Trackpads send small fractional pixel deltas and pass through as they are.
  const notch = e.deltaMode === 0 && (Math.abs(e.deltaY) >= 50 || Math.abs(e.deltaX) >= 50) && Number.isInteger(e.deltaY);
  const unit = e.deltaMode === 1 ? 18 : e.deltaMode === 2 ? innerHeight : notch ? 0.18 : 1;
  wheel.x -= e.deltaX * unit;
  wheel.y -= e.deltaY * unit;
  if (!wheel.queued) {
    wheel.queued = true;
    requestAnimationFrame(() => {
      send(MSG.scroll, f32(Math.max(-9999, Math.min(9999, wheel.x)), Math.max(-9999, Math.min(9999, wheel.y))));
      wheel = { x: 0, y: 0, queued: false };
    });
  }
}, { passive: false });

/* Keyboard: physical keys go as key codes; soft keyboards type text. */
const heldKeys = new Map(); // code -> flags, released if focus leaves mid-press
function releaseKeys() {
  for (const code of heldKeys.keys()) {
    const b = new DataView(new ArrayBuffer(6));
    b.setUint16(0, code);
    send(MSG.keyUp, new Uint8Array(b.buffer));
  }
  heldKeys.clear();
}
addEventListener("blur", releaseKeys);
document.addEventListener("visibilitychange", () => document.visibilityState === "hidden" && releaseKeys());

function keyMsg(e, down) {
  const code = MAC_KEYS[e.code];
  if (code === undefined) return false;
  if (down) heldKeys.set(code, 0); else heldKeys.delete(code);
  const flags = macFlags(e);
  const text = down && e.key.length === 1 && !e.ctrlKey && !e.metaKey && !e.altKey ? e.key : "";
  const t = new TextEncoder().encode(text);
  const b = new DataView(new ArrayBuffer(down ? 8 + t.length : 6));
  b.setUint16(0, code); b.setUint32(2, flags);
  if (down) { b.setUint16(6, t.length); new Uint8Array(b.buffer).set(t, 8); }
  send(down ? MSG.keyDown : MSG.keyUp, new Uint8Array(b.buffer));
  return true;
}

document.addEventListener("keydown", (e) => {
  if ($("#viewer").hidden || document.activeElement === $("#typer") || e.isComposing) return;
  // ⌘V / Ctrl+V pastes *this* device's clipboard into the remote (see paste below).
  if ((e.metaKey || e.ctrlKey) && e.code === "KeyV" && !e.altKey && !e.shiftKey) return;
  if (keyMsg(e, true)) e.preventDefault();
});
document.addEventListener("keyup", (e) => {
  if ($("#viewer").hidden || document.activeElement === $("#typer")) return;
  if (keyMsg(e, false)) e.preventDefault();
});

document.addEventListener("paste", (e) => {
  if ($("#viewer").hidden || document.activeElement === $("#typer") || !viewer.gotKey) return;
  const text = e.clipboardData?.getData("text/plain");
  if (!text) return;
  e.preventDefault();
  const bytes = new TextEncoder().encode(text.slice(0, 20000));
  for (let i = 0; i < bytes.length; i += 4000) {
    let end = Math.min(bytes.length, i + 4000);
    while (end < bytes.length && (bytes[end] & 0xc0) === 0x80) end--; // whole characters only
    send(MSG.text, bytes.subarray(i, end));
    i = end - 4000;
  }
  toast(text.length > 20000 ? "Pasted the first 20,000 characters" : "Pasted");
});

const typer = $("#typer");
function tapKey(code) {
  const b = new DataView(new ArrayBuffer(8));
  b.setUint16(0, code);
  send(MSG.keyDown, new Uint8Array(b.buffer));
  send(MSG.keyUp, new Uint8Array(b.buffer).subarray(0, 6));
}
typer.addEventListener("beforeinput", (e) => {
  e.preventDefault();
  if (e.inputType === "deleteContentBackward") tapKey(51);
  else if (e.inputType === "insertLineBreak" || e.inputType === "insertParagraph") tapKey(36);
  else if (e.data) send(MSG.text, new TextEncoder().encode(e.data));
});
typer.addEventListener("keydown", (e) => {
  // Hardware keys while the soft keyboard has focus: arrows, Escape, Tab.
  if (["ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown", "Escape", "Tab"].includes(e.key)) {
    e.preventDefault();
    keyMsg(e, true); keyMsg(e, false);
  }
});
typer.addEventListener("blur", () => $("#kbd").setAttribute("aria-pressed", "false"));

$("#kbd").addEventListener("click", () => {
  if (document.activeElement === typer) { typer.blur(); viewer.el?.focus(); return; }
  typer.focus();
  $("#kbd").setAttribute("aria-pressed", "true");
});
$("#full").addEventListener("click", () => {
  if (document.fullscreenElement) document.exitFullscreen();
  else $("#viewer").requestFullscreen?.({ navigationUI: "hide" }).catch(() => toast("Full screen is not available here"));
});
$("#back").addEventListener("click", closeViewer);
document.querySelectorAll("[data-nav]").forEach((b) => b.addEventListener("click", () => send(MSG.nav, [Number(b.dataset.nav)])));

/* The bar hides while you work with a mouse and returns when you reach for it. */
let barTimer = 0;
function showBar(e) {
  const bar = $("#bar");
  if (e && e.clientY > 120 && bar.classList.contains("hide")) return;
  bar.classList.remove("hide");
  clearTimeout(barTimer);
  if (matchMedia("(hover: hover) and (pointer: fine)").matches) {
    barTimer = setTimeout(() => !bar.matches(":hover") && bar.classList.add("hide"), 2600);
  }
}
$("#bar").addEventListener("mouseleave", () => showBar());

document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "visible" && !$("#viewer").hidden && viewer.device && !viewer.wake) {
    navigator.wakeLock?.request("screen").then((l) => (viewer.wake = l)).catch(() => {});
  }
});

function resume() {
  if (document.hidden) return;
  if (!$("#home").hidden) refresh();
  else if (!$("#viewer").hidden && !viewer.closing && viewer.ws?.readyState === WebSocket.CLOSED && viewer.retries > 0) {
    viewer.retries = 1;
    connect();
  }
}
window.addEventListener("online", resume);
window.addEventListener("pageshow", resume);
document.addEventListener("visibilitychange", resume);
$("#refresh").addEventListener("click", refresh);
boot();
