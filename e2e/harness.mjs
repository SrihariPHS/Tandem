// Starts a throwaway host with the synthetic screen and drives it with real browsers.
import { spawn, execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { chromium, webkit } from "playwright-core";

export const BIN = process.env.TANDEM_BIN;
if (!BIN) throw new Error("Set TANDEM_BIN to a tandem built with --features test-screen");
export const PORT = process.env.TANDEM_PORT ?? String(21000 + (process.pid % 900));
export const BASE = `http://127.0.0.1:${PORT}`;
export const ALL = { view: true, control: true, commands: true, clipboard: true, files: true };
export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** Shells opened by a test keep their history to themselves. */
const quiet = (dir) => process.platform === "win32" ? {} : { SHELL: "/bin/sh", HISTFILE: join(dir, "history"), ZDOTDIR: dir };

export class Host {
  dir = mkdtempSync(join(tmpdir(), "tandem-test-"));
  async start(env = {}) {
    this.child = spawn(BIN, ["run"], { env: { ...process.env, TANDEM_PORT: PORT, TANDEM_DATA_DIR: this.dir, TANDEM_FILES_DIR: join(this.dir, "files"), ...quiet(this.dir), ...env }, stdio: ["ignore", "ignore", "pipe"] });
    this.log = "";
    this.child.stderr.on("data", (d) => (this.log += d));
    for (let i = 0; i < 100; i++) {
      if (await fetch(BASE + "/api/hello").then((r) => r.ok, () => false)) break;
      if (this.child.exitCode !== null) throw new Error("host exited: " + this.log);
      await sleep(50);
    }
    this.token = JSON.parse(readFileSync(join(this.dir, "tandem.json"))).adminToken;
    // Viewing needs the Tailscale address, which arrives a moment later.
    for (let i = 0; i < 40 && (await this.state()).tailscale === "checking"; i++) await sleep(50);
    return this;
  }
  get pid() { return this.child.pid; }
  async state() { return (await fetch(BASE + "/api/admin/state", { headers: { authorization: `Bearer ${this.token}` } })).json(); }
  async act(body) {
    const r = await fetch(BASE + "/api/admin/do", { method: "POST", headers: { authorization: `Bearer ${this.token}`, "content-type": "application/json" }, body: JSON.stringify(body) });
    if (!r.ok) throw new Error(await r.text());
  }
  async permit(id, permissions) {
    return fetch(`${BASE}/api/admin/devices/${id}/permissions`, { method: "PATCH", headers: { authorization: `Bearer ${this.token}`, "content-type": "application/json" }, body: JSON.stringify(permissions) });
  }
  async code(permissions = ALL) {
    await this.act({ do: "newCode", permissions });
    return (await this.state()).code;
  }
  async pairToken(permissions = ALL) {
    const { digits } = await this.code(permissions);
    return (await (await post("/api/pair", { name: "Test", code: digits })).json()).token;
  }
  get running() { return this.child && this.child.exitCode === null && this.child.signalCode === null; }
  stop(signal = "SIGTERM") { return new Promise((r) => { this.child.once("exit", r); this.child.kill(signal); }); }
  async destroy() { if (this.running) await this.stop("SIGKILL"); rmSync(this.dir, { recursive: true, force: true }); }
}

export const post = (path, body, headers = {}) => fetch(BASE + path, { method: "POST", headers: { "content-type": "application/json", ...headers }, body: JSON.stringify(body) });

export async function browser(kind = "chrome") {
  return kind === "webkit" ? webkit.launch(process.env.WEBKIT ? { executablePath: process.env.WEBKIT } : {}) : chromium.launch(process.env.CHROME ? { executablePath: process.env.CHROME } : { channel: process.env.CHROME_CHANNEL ?? "chrome" });
}

export async function phone(b, landscape = false) {
  const size = landscape ? { width: 852, height: 393 } : { width: 393, height: 852 };
  const c = await b.newContext({ viewport: size, deviceScaleFactor: 3, hasTouch: true });
  const p = await c.newPage();
  p.errors = [];
  p.on("pageerror", (e) => p.errors.push(e.message));
  await p.addInitScript(() => {
    const O = RTCPeerConnection;
    window.pcs = [];
    // When each step of opening happened, to show where time goes.
    window.marks = [];
    const mark = (what) => window.marks.push([what, Math.round(performance.now())]);
    addEventListener("click", () => { window.marks = []; mark("tap"); }, true);
    window.RTCPeerConnection = class extends O {
      constructor(...a) {
        super(...a);
        window.pcs.push(this);
        this.addEventListener("connectionstatechange", () => mark(this.connectionState));
        this.addEventListener("track", (e) => e.track.addEventListener("unmute", () => mark("video arriving")));
      }
    };
    const S = WebSocket;
    window.WebSocket = class extends S { constructor(...a) { super(...a); window.socket = this; this.addEventListener("open", () => mark("socket")); this.addEventListener("message", (e) => typeof e.data === "string" && ["hello", "answer"].includes(JSON.parse(e.data).t) && mark(JSON.parse(e.data).t)); } };
    window.hostStats = () => new Promise((r) => {
      const ws = window.socket;
      const f = (e) => { const m = typeof e.data === "string" && JSON.parse(e.data); if (m?.t === "stats") { ws.removeEventListener("message", f); r(m); } };
      ws.addEventListener("message", f);
      ws.send('{"t":"stats"}');
    });
    // Reads the clock drawn into the synthetic screen.
    window.readDelay = () => {
      const v = document.querySelector("video"), c = (window.probe ??= new OffscreenCanvas(480, 4)), x = c.getContext("2d", { willReadFrequently: true });
      x.drawImage(v, 0, v.videoHeight / 36, v.videoWidth, v.videoHeight / 36, 0, 0, 480, 4);
      const d = x.getImageData(0, 2, 480, 1).data;
      let ms = 0;
      for (let i = 47; i >= 0; i--) ms = ms * 2 + (d[(i * 10 + 5) * 4] > 128 ? 1 : 0);
      return Date.now() - ms;
    };
  });
  return p;
}

export const live = (p, timeout = 15000) => p.waitForFunction(() => {
  const v = document.querySelector("video");
  if (!v || v.videoWidth < 64 || !document.querySelector("canvas[hidden]")) return false;
  const d = window.readDelay();
  return d >= -5 && d < 2000;
}, null, { timeout, polling: 20 });

export const cpuSeconds = (pid) => {
  const t = execFileSync("ps", ["-o", "time=", "-p", pid]).toString().trim().split(/[:-]/).map(Number);
  return t.reduce((a, b) => a * 60 + b, 0);
};
export const rssMb = (pid) => Number(execFileSync("ps", ["-o", "rss=", "-p", pid])) / 1024;
