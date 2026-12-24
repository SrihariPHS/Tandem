// Photographs every setup state from fixtures, for design review.
import { createServer } from "node:http";
import { existsSync, mkdirSync, readFileSync } from "node:fs";
import { extname, join } from "node:path";
import QRCode from "qrcode";
import { browser } from "./harness.mjs";

const out = process.argv[2], root = new URL("../ui/dist/", import.meta.url).pathname;
mkdirSync(out, { recursive: true });
const yes = { view: true, control: true, commands: false, clipboard: true, files: false };
const base = { version: 1, id: "a", name: "Kitchen iMac", os: "macos", enabled: true, tailscale: "ok", address: "100.64.0.1", screenAllowed: true, inputAllowed: true, openAtLogin: true, requests: [], code: null, sessions: [], devices: [] };
const t = Math.floor(Date.now() / 1000);
const devices = [{ id: "1", name: "pixel-9", permissions: yes, lastSeen: t - 30 }, { id: "2", name: "ipad", permissions: yes, lastSeen: t - 90000 }];
// A real code, for an address nobody can reach.
const qr = await QRCode.toString("http://100.64.0.1:48800/#pair=0123456789abcdef0123456789abcdef", { type: "svg", margin: 1 });
const states = {
  "1-start": { ...base, tailscale: "notInstalled", screenAllowed: false, inputAllowed: false },
  "2-permissions": { ...base, screenAllowed: false, inputAllowed: false },
  "3-ready": base,
  "4-code": { ...base, code: { digits: "482913", url: "", qr, expires: t + 300 } },
  "5-asking": { ...base, requests: [{ id: "r", name: "pixel-9" }] },
  "6-viewing": { ...base, devices, sessions: [{ id: "s", grant: "1", name: "pixel-9", viewing: true }] },
  "7-devices": { ...base, devices },
  "8-off": { ...base, enabled: false, devices },
};
const nearby = [{ id: "b", name: "Study PC", os: "windows", addr: "100.64.0.2", online: true, tandem: true }, { name: "nas", os: "linux", addr: "100.64.0.3", online: true, tandem: false },
  { id: "c", name: "pixel-9", os: "android", addr: "100.64.0.4", online: true, tandem: true }, { name: "Garage laptop", os: "windows", addr: "100.64.0.5", online: false, tandem: false }];
let around = nearby, current = base;
const types = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".svg": "image/svg+xml", ".png": "image/png" };
const server = createServer((q, r) => {
  const path = new URL(q.url, "http://x").pathname;
  const json = (v) => { r.setHeader("content-type", "application/json"); r.end(JSON.stringify(v)); };
  if (path === "/api/admin/state") return q.url.endsWith("since=0") ? json(current) : undefined;
  if (path === "/api/hello") return json({ product: "tandem", id: "a", name: "Kitchen iMac", os: "macos", enabled: true });
  if (path === "/api/pair") return json({ status: "waiting", ticket: "x" });
  if (path === "/api/devices") return json({ devices: around });
  if (path.startsWith("/api")) return;
  const f = join(root, path === "/" ? "index.html" : path);
  if (!existsSync(f)) return r.writeHead(404).end();
  r.setHeader("content-type", types[extname(f)] ?? "application/octet-stream");
  r.end(readFileSync(f));
}).listen(0, "127.0.0.1");
await new Promise((r) => server.once("listening", r));
// The page calls the computer at its own port when served over plain http.
const url = `http://127.0.0.1:${server.address().port}/`;
const b = await browser();
for (const scheme of ["light", "dark"]) {
  for (const [name, s] of Object.entries(states)) {
    current = s;
    const p = await b.newPage({ viewport: { width: 560, height: 450 }, deviceScaleFactor: 2, colorScheme: scheme });
    await p.goto(url + "#local=x");
    await p.waitForSelector("main h1");
    if (name.startsWith("7")) await p.getByRole("button", { name: /pixel-9/ }).click();
    await p.screenshot({ path: join(out, `computer-${name}-${scheme}.png`), fullPage: true });
    await p.close();
  }
  // The app's other side: using devices from this computer.
  const known = () => localStorage.setItem("tandem.computers", JSON.stringify([
    { id: "c", name: "pixel-9", os: "android", addr: "100.64.0.4", token: "x", lastUsed: 1 }, { id: "d", name: "Garage laptop", os: "windows", addr: "100.64.0.5", token: "x", lastUsed: 1 }]));
  for (const [name, setup, found, act] of [
    ["none", null, []], ["found", null, nearby], ["list", known, nearby],
    ["pair", known, nearby, (p) => p.getByRole("button", { name: /Study PC/ }).click()],
  ]) {
    current = { ...base, devices, sessions: [{ id: "s", grant: "1", name: "pixel-9", viewing: true }] };
    around = found;
    const p = await b.newPage({ viewport: { width: 560, height: 720 }, deviceScaleFactor: 2, colorScheme: scheme });
    if (setup) await p.addInitScript(setup);
    await p.goto(url + "#local=x");
    await p.getByRole("button", { name: "Other devices" }).click();
    await p.waitForTimeout(500);
    await act?.(p);
    await p.waitForTimeout(400);
    await p.screenshot({ path: join(out, `other-${name}-${scheme}.png`) });
    await p.close();
  }
  around = nearby;
  const phone = async (name, setup, act) => {
    const c = await b.newContext({ viewport: { width: 393, height: 852 }, deviceScaleFactor: 2, colorScheme: scheme });
    const p = await c.newPage();
    if (setup) await p.addInitScript(setup);
    await p.goto(url);
    await p.waitForSelector("main h1");
    await act?.(p);
    await p.waitForTimeout(400);
    await p.screenshot({ path: join(out, `phone-${name}-${scheme}.png`) });
    await c.close();
  };
  await phone("1-connect");
  await phone("2-waiting", null, (p) => p.getByRole("button", { name: "Ask to connect" }).click());
  await phone("3-code", null, (p) => p.getByRole("button", { name: "I have a code" }).click());
  const one = () => localStorage.setItem("tandem.computers", JSON.stringify([{ id: "a", name: "Kitchen iMac", os: "macos", addr: "127.0.0.1", token: "x", lastUsed: 1 }]));
  await phone("4-home", one);
  await phone("5-add", one, (p) => p.getByRole("button", { name: "Add a device" }).click());
}
await b.close();
server.close();
server.closeAllConnections();
