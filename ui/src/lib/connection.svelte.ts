import { socketUrl } from "./api";
import { paired } from "./paired.svelte";
import type { HostState, InputEvent, Paired } from "./types";

export type Status = "connecting" | "ready" | "lost" | "ended";
export interface Quality { maxEdge: number; fps: number; kbps: number }

const PING_EVERY = 5000;
/** A busy mobile link can take seconds to answer; a dead one never does. */
const PATIENCE = 5000;
/** What a slow device is asked to cope with instead, step by step. */
const EASIER = [{ maxEdge: Infinity, fps: 60 }, { maxEdge: 1920, fps: 30 }, { maxEdge: 1280, fps: 30 }, { maxEdge: 1280, fps: 15 }, { maxEdge: 960, fps: 10 }] as const;
const reasons: Record<string, (name: string) => string> = {
  stopped: (name) => `${name} ended this session.`,
  revoked: (name) => `This device is no longer allowed on ${name}.`,
  unpaired: (name) => `This device is no longer allowed on ${name}.`,
  off: (name) => `Connections are switched off on ${name}.`,
};

/**
 * One computer. Stays open while you look at others, so terminals and settings
 * are where you left them, and quietly reconnects whenever the network allows.
 */
export class Connection {
  status = $state<Status>("connecting");
  /** Why it ended, for good. */
  ended = $state("");
  notice = $state("");
  info = $state<HostState>();
  stream = $state<MediaStream>();
  display = $state<number>();
  /** False while someone at the other computer still has to choose a screen; until then its video is black. */
  picture = $state(true);
  /** Nobody there chose a screen. */
  refused = $state(false);
  clip = $state<string>();
  delay = $state<number>();

  /** Called while the last picture can still be kept. */
  beforeDrop: (() => void) | undefined;

  #ws: WebSocket | undefined;
  #pc: RTCPeerConnection | undefined;
  #keys: RTCDataChannel | undefined;
  #moves: RTCDataChannel | undefined;
  #n = 0;
  #tries = 0;
  #retry: ReturnType<typeof setTimeout> | undefined;
  #pinger: ReturnType<typeof setInterval> | undefined;
  #heard = 0;
  #watching = false;
  #quality: Quality = { maxEdge: 1920, fps: 60, kbps: 20_000 };
  /** How far to ease off for a device that cannot decode everything it is sent. Remembered, so it only struggles once. */
  #strain = Math.min(Number(localStorage.getItem("tandem.strain")) || 0, EASIER.length - 1);
  #pace: ReturnType<typeof setInterval> | undefined;
  #terminals = new Map<number, (data: Uint8Array) => void>();
  #exits = new Map<number, () => void>();
  #opening: ((id: number) => void)[] = [];

  constructor(readonly computer: Paired) { this.#connect(); }

  #connect() {
    clearTimeout(this.#retry);
    this.#dropView();
    this.#ws?.close();
    if (this.status === "ready") this.status = "lost";
    else if (this.status !== "lost") this.status = "connecting";
    const ws = new WebSocket(socketUrl(this.computer.addr));
    ws.binaryType = "arraybuffer";
    this.#ws = ws;
    // A phone that changed network may otherwise wait minutes for a dead socket.
    const patience = setTimeout(() => ws.close(), PATIENCE);
    ws.onopen = () => ws.send(JSON.stringify({ token: this.computer.token }));
    ws.onmessage = (e) => {
      if (this.#ws !== ws) return;
      this.#heard = Date.now();
      clearTimeout(patience);
      if (typeof e.data === "string") this.#receive(JSON.parse(e.data));
      else this.#output(new Uint8Array(e.data));
    };
    ws.onclose = (e) => {
      clearTimeout(patience);
      if (this.#ws !== ws) return;
      clearInterval(this.#pinger);
      this.#dropView();
      if (e.code === 4001 || e.code === 4003) {
        this.ended = reasons[e.reason]?.(this.computer.name) ?? "The session ended.";
        this.status = "ended";
        if (e.reason === "revoked" || e.reason === "unpaired") paired.remove(this.computer.id);
        return;
      }
      this.status = "lost";
      if (!document.hidden) this.#retry = setTimeout(() => this.#connect(), Math.min(2000, 250 * 2 ** this.#tries++));
    };
  }

  #say(m: object) {
    if (this.#ws?.readyState === WebSocket.OPEN && this.status === "ready") this.#ws.send(JSON.stringify(m));
  }

  #receive(m: any) {
    switch (m.t) {
      case "hello":
        this.status = "ready";
        this.#tries = 0;
        paired.change(this.computer.id, { name: m.name, os: m.os, lastUsed: Date.now() });
        clearInterval(this.#pinger);
        this.#pinger = setInterval(() => this.#check(PATIENCE), PING_EVERY);
        for (const id of this.#terminals.keys()) this.#say({ t: "termAttach", id, cols: 80, rows: 24 });
        break;
      case "state": {
        const first = !this.info || !this.#pc;
        this.info = m;
        if (first && this.#watching) this.#startView();
        break;
      }
      case "answer":
        this.display = m.display ?? this.display;
        this.picture = !m.waits;
        this.refused = false;
        this.#pc?.setRemoteDescription({ type: "answer", sdp: m.sdp }).catch(() => this.#startView());
        break;
      case "ice":
        this.#pc?.addIceCandidate({ candidate: m.candidate, sdpMid: m.mid, sdpMLineIndex: m.line }).catch(() => {});
        break;
      case "picture": this.picture = true; break;
      case "noPicture": this.refused = true; break;
      case "display": this.display = m.id; break;
      case "pong": this.delay = performance.now() - m.n; break;
      case "clip": this.clip = m.text; break;
      case "clipSaved": this.notice = `Copied to ${this.computer.name}.`; break;
      case "termOpen": this.#opening.shift()?.(m.id); break;
      case "termExit": this.#exits.get(m.id)?.(); this.#forget(m.id); break;
      case "error": this.notice = m.message; break;
    }
  }

  /* Picture */

  watch(quality: Quality) {
    this.#watching = true;
    this.#quality = quality;
    if (this.status === "ready" && !this.#pc) this.#startView();
  }

  /** Asks the person at the other computer again. */
  askAgain() {
    this.refused = false;
    this.#startView();
  }

  unwatch() {
    this.#watching = false;
    this.#say({ t: "hide" });
    this.#dropView();
  }

  setQuality(q: Quality) {
    if (JSON.stringify(q) === JSON.stringify(this.#quality)) return;
    this.#quality = q;
    this.#say({ t: "quality", ...this.#bearable() });
  }

  /** Someone chose a picture setting themselves: give the device another chance. */
  forgetStrain() {
    this.#strain = 0;
    localStorage.removeItem("tandem.strain");
  }

  #bearable(): Quality {
    const q = this.#quality, easier = EASIER[this.#strain]!;
    return { ...q, maxEdge: Math.min(q.maxEdge, easier.maxEdge), fps: Math.min(q.fps, easier.fps) };
  }

  /** An old phone can fall so far behind that it shows nothing. Notice, and ask for less. */
  #keepPace(pc: RTCPeerConnection) {
    let dropped = 0, decoded = 0, behind = 0;
    clearInterval(this.#pace);
    this.#pace = setInterval(async () => {
      const report = [...(await pc.getStats()).values()].find((r) => r.type === "inbound-rtp" && r.kind === "video");
      if (this.#pc !== pc || !report) return;
      const lost = report.framesDropped - dropped, shown = report.framesDecoded - decoded;
      dropped = report.framesDropped;
      decoded = report.framesDecoded;
      // A still screen sends almost nothing, which says nothing about speed.
      behind = lost >= 5 && lost > shown * 0.4 ? behind + 1 : 0;
      const stuck = !decoded && lost >= 5;
      if ((behind < 2 && !stuck) || this.#strain === EASIER.length - 1) return;
      behind = 0;
      this.#strain = Math.min(this.#strain + (stuck ? 2 : 1), EASIER.length - 1);
      localStorage.setItem("tandem.strain", String(this.#strain));
      this.#say({ t: "quality", ...this.#bearable() });
    }, 1000);
  }

  async #startView() {
    this.#dropView();
    // The host says when this changes, and that starts the picture.
    if (!this.info?.permissions.view || !this.info.screenAllowed) return;
    const pc = new RTCPeerConnection();
    this.#pc = pc;
    const video = pc.addTransceiver("video", { direction: "recvonly" });
    if ("jitterBufferTarget" in video.receiver) video.receiver.jitterBufferTarget = 0;
    this.#keys = pc.createDataChannel("input");
    this.#moves = pc.createDataChannel("moves", { ordered: false, maxRetransmits: 0 });
    pc.ontrack = (e) => { if (this.#pc === pc) this.stream = new MediaStream([e.track]); };
    pc.onicecandidate = ({ candidate: c }) => c?.candidate && this.#say({ t: "ice", candidate: c.candidate, mid: c.sdpMid ?? "0", line: c.sdpMLineIndex ?? 0 });
    let grace: ReturnType<typeof setTimeout> | undefined;
    pc.onconnectionstatechange = () => {
      if (this.#pc !== pc) return clearTimeout(grace);
      clearTimeout(grace);
      if (pc.connectionState === "connected") {
        this.#say({ t: "quality", ...this.#bearable() });
        this.#keepPace(pc);
      }
      if (pc.connectionState === "disconnected") grace = setTimeout(() => this.#pc === pc && this.wake(true), 1500);
      if (pc.connectionState === "failed") this.wake(true);
    };
    await pc.setLocalDescription();
    if (this.#pc === pc) this.#say({ t: "view", sdp: pc.localDescription!.sdp, display: this.display, maxEdge: this.#bearable().maxEdge, fps: this.#bearable().fps });
  }

  #dropView() {
    const pc = this.#pc;
    this.#pc = this.#keys = this.#moves = undefined;
    clearInterval(this.#pace);
    if (pc) this.beforeDrop?.();
    pc?.close();
  }

  showDisplay(id: number) { this.#say({ t: "display", id }); }

  input(e: InputEvent) {
    // Movement is deliberately lossy for low latency. Button edges are stateful
    // and must stay ordered, or a phone tap can lose its down or up event.
    if (e.k === "move" || e.k === "scroll") {
      if (this.#moves?.readyState === "open") this.#moves.send(JSON.stringify({ ...e, n: ++this.#n }));
    } else if (this.#keys?.readyState === "open") {
      this.#keys.send(JSON.stringify(e));
    }
  }

  /** For measurements only. */
  stats() { return this.#pc?.getStats(); }

  /* Recovery */

  /** The page is visible or the network is back: check at once, don't wait for a timer. */
  wake(restartView = false) {
    if (this.status === "ended") return;
    if (this.status !== "ready" || this.#ws?.readyState !== WebSocket.OPEN) {
      this.#tries = 0;
      return this.#connect();
    }
    this.#check(2000, () => this.#watching && (restartView || !this.#pc) && this.#startView());
    if (this.#watching && !this.#pc) this.#startView();
  }

  /** Asks for a sign of life. A lost network often closes nothing, so silence means start again. */
  #check(patience: number, alive?: () => void) {
    const ws = this.#ws, before = this.#heard;
    this.#say({ t: "ping", n: performance.now() });
    setTimeout(() => {
      if (this.#ws !== ws || document.hidden) return;
      if (this.#heard === before) this.#connect();
      else alive?.();
    }, patience);
  }

  sleep() {
    this.#say({ t: "hide" });
    this.#dropView();
  }

  close() {
    this.status = "ended";
    clearTimeout(this.#retry);
    clearInterval(this.#pinger);
    this.#dropView();
    const ws = this.#ws;
    this.#ws = undefined;
    ws?.close();
  }

  /* Clipboard */

  copyTo(text: string) { this.#say({ t: "clipSet", text }); }
  copyFrom() { this.clip = undefined; this.#say({ t: "clipGet" }); }

  /* Terminals */

  openTerminal(cols: number, rows: number, opened: (id: number) => void) {
    this.#opening.push(opened);
    this.#say({ t: "termOpen", cols, rows });
  }
  attachTerminal(id: number, cols: number, rows: number, data: (d: Uint8Array) => void, exit: () => void, request = true) {
    this.#terminals.set(id, data);
    this.#exits.set(id, exit);
    if (request) this.#say({ t: "termAttach", id, cols, rows });
  }
  detachTerminal(id: number) {
    this.#forget(id);
    this.#say({ t: "termDetach", id });
  }
  resizeTerminal(id: number, cols: number, rows: number) { this.#say({ t: "termSize", id, cols, rows }); }
  closeTerminal(id: number) { this.#say({ t: "termClose", id }); }
  type(id: number, text: string) {
    if (this.#ws?.readyState !== WebSocket.OPEN) return;
    const data = new TextEncoder().encode(text);
    const frame = new Uint8Array(5 + data.length);
    frame[0] = 1;
    new DataView(frame.buffer).setUint32(1, id);
    frame.set(data, 5);
    this.#ws.send(frame);
  }
  #forget(id: number) { this.#terminals.delete(id); this.#exits.delete(id); }
  #output(frame: Uint8Array) {
    if (frame[0] !== 1) return;
    this.#terminals.get(new DataView(frame.buffer).getUint32(1))?.(frame.subarray(5));
  }
}

const open = new Map<string, Connection>();

export function connectionTo(computer: Paired): Connection {
  const existing = open.get(computer.id);
  if (existing && existing.status !== "ended" && existing.computer.token === computer.token) return existing;
  const fresh = new Connection(computer);
  open.set(computer.id, fresh);
  return fresh;
}

export function forget(id: string) {
  open.get(id)?.close();
  open.delete(id);
}

document.addEventListener("visibilitychange", () => {
  for (const c of open.values()) document.hidden ? c.sleep() : c.wake();
});
addEventListener("online", () => { for (const c of open.values()) c.wake(true); });
