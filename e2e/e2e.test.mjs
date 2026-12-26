import assert from "node:assert/strict";
import { existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { after, before, beforeEach, test } from "node:test";
import { ALL, BASE, PORT, browser, Host, live, phone, post, sleep } from "./harness.mjs";

let host, b;
before(async () => { b = await browser(process.env.VIEWER); });
after(async () => { await b?.close(); await host?.destroy(); });
beforeEach(async () => { await host?.destroy(); host = await new Host().start(); });

async function connected(permissions = ALL) {
  const p = await phone(b);
  await p.goto(`${BASE}/#${(await host.code(permissions)).url.split("#")[1]}`);
  if (permissions.view) await live(p);
  return p;
}
const socket = async (token) => {
  const ws = new WebSocket(`ws://127.0.0.1:${PORT}/api/session`);
  const got = [];
  ws.addEventListener("message", (e) => typeof e.data === "string" && got.push(JSON.parse(e.data)));
  const closed = new Promise((r) => ws.addEventListener("close", (e) => r(e)));
  await new Promise((r) => ws.addEventListener("open", r));
  ws.send(JSON.stringify({ token }));
  return { ws, got, closed, say: (m) => ws.send(JSON.stringify(m)), until: async (f) => { for (let i = 0; i < 100; i++) { const m = got.find(f); if (m) return m; await sleep(30); } throw new Error("never arrived: " + JSON.stringify(got)); } };
};

test("scan the code, see the screen, and the computer shows who is watching", async () => {
  const p = await connected();
  assert.equal((await host.state()).sessions[0].viewing, true);
  assert.equal(new URL(p.url()).hash, "", "the secret must leave the address bar");
  assert.deepEqual(p.errors, []);
});

test("scan locally and reopen after discovery advertises the host on Tailscale", async () => {
  const p = await connected();
  const { id } = await (await fetch(BASE + "/api/hello")).json();
  // No packet should ever leave loopback with a local pairing token.
  const device = { id, here: true, addr: "100.64.0.2", name: "Discovered", online: true, tandem: true, os: "macos" };
  await p.route(BASE + "/api/devices", (route) => route.fulfill({ json: { devices: [device] } }));
  await p.goto(BASE + "/");
  await p.waitForFunction(() => JSON.parse(localStorage.getItem("tandem.computers"))[0].name === "Discovered");
  assert.equal(await p.evaluate(() => JSON.parse(localStorage.getItem("tandem.computers"))[0].addr), "127.0.0.1");
  await p.locator(".device").first().click();
  await live(p);
  await p.context().close();
});

test("a stranger gets nothing without pairing", async () => {
  assert.equal((await fetch(BASE + "/api/devices")).status, 401);
  assert.equal((await post("/api/files?name=x", {}, { authorization: "Bearer nope" })).status, 401);
  assert.equal((await fetch(BASE + "/api/admin/state")).status, 403);
  const s = await socket("nope");
  assert.equal((await s.closed).code, 4003);
  assert.deepEqual(s.got, []);
});

test("a device's own token cannot change settings", async () => {
  const token = await host.pairToken();
  const r = await post("/api/admin/do", { do: "enable", on: false }, { authorization: `Bearer ${token}` });
  assert.equal(r.status, 403);
});

test("wrong codes run out", async () => {
  const { digits } = await host.code();
  for (let i = 0; i < 5; i++) assert.equal((await post("/api/pair", { code: "000000x" })).status, 403);
  assert.equal((await post("/api/pair", { code: digits })).status, 403);
});

test("removing a device cuts it off mid-session", async () => {
  const p = await connected();
  const device = (await host.state()).devices[0];
  await host.act({ do: "revoke", device: device.id });
  await p.getByText("no longer allowed").waitFor({ timeout: 3000 });
  assert.equal((await host.state()).sessions.length, 0);
  await p.reload();
  await p.getByRole("button", { name: "Ask to connect" }).waitFor();
});

test("disconnect now ends the picture, and switching off keeps everyone out", async () => {
  const p = await connected();
  await host.act({ do: "disconnect", session: null });
  await p.getByText("ended this session").waitFor({ timeout: 3000 });
  await host.act({ do: "enable", on: false });
  await p.getByRole("button", { name: "Connect again" }).click();
  await p.getByText("Connections are switched off on").waitFor({ timeout: 5000 });
});

test("each permission is enforced by the computer, not the page", async () => {
  const s = await socket(await host.pairToken({ view: false, control: false, commands: false, clipboard: false, files: false }));
  await s.until((m) => m.t === "state");
  for (const m of [{ t: "view", sdp: "v=0" }, { t: "termOpen", cols: 80, rows: 24 }, { t: "clipGet" }, { t: "clipSet", text: "x" }]) {
    s.got.length = 0;
    s.say(m);
    assert.match((await s.until((e) => e.t === "error")).message, /not allowed/);
  }
  s.ws.close();
});

test("taking viewing away stops the picture without ending the session", async () => {
  const p = await connected();
  const d = (await host.state()).devices[0];
  await host.permit(d.id, { ...ALL, view: false });
  await p.getByText("Viewing is off").waitFor({ timeout: 3000 });
  assert.equal((await host.state()).sessions[0].viewing, false);
  await host.permit(d.id, ALL);
  await live(p);
});

test("commands keep running through a lost connection and replay on return", { skip: process.platform === "win32" }, async () => {
  const token = await host.pairToken();
  const one = await socket(token);
  one.ws.binaryType = "arraybuffer";
  await one.until((m) => m.t === "state");
  one.say({ t: "termOpen", cols: 80, rows: 24 });
  const { id } = await one.until((m) => m.t === "termOpen");
  const frame = (t) => Uint8Array.from([1, 0, 0, 0, id, ...Buffer.from(t)]);
  one.ws.send(frame("sleep 1; echo still-$((40+2))\n"));
  await sleep(300);
  one.ws.close();
  await sleep(1500);
  const two = await socket(token);
  two.ws.binaryType = "arraybuffer";
  let text = "";
  two.ws.addEventListener("message", (e) => typeof e.data !== "string" && (text += Buffer.from(e.data).subarray(5)));
  assert.equal((await two.until((m) => m.t === "state")).terminals[0].id, id);
  two.say({ t: "termAttach", id, cols: 80, rows: 24 });
  for (let i = 0; i < 60 && !text.includes("still-42"); i++) await sleep(50);
  assert.match(text, /still-42/);
  // Another device must not see it.
  const other = await socket(await host.pairToken());
  assert.deepEqual((await other.until((m) => m.t === "state")).terminals, []);
  other.say({ t: "termAttach", id, cols: 80, rows: 24 });
  await other.until((m) => m.t === "termExit");
  two.ws.close(); other.ws.close();
});

const keptPicture = (p) => p.evaluate(() => {
  const c = document.querySelector("canvas");
  return !c.hidden && c.width > 64 && c.getContext("2d").getImageData(0, c.height / 2, c.width, 1).data.some((v, i) => i % 4 < 3 && v > 100);
});

// A machine that stalls or drops off the network closes nothing.
test("a silent computer is noticed, and its last picture stays", { skip: process.platform === "win32" }, async () => {
  const p = await connected();
  process.kill(host.pid, "SIGSTOP");
  const t = Date.now();
  try {
    await p.getByText("Reconnecting").waitFor({ timeout: 13000 });
    console.log(`# noticed after ${Date.now() - t} ms`);
    assert.ok(await keptPicture(p), "the last picture stays while reconnecting");
  } finally {
    process.kill(host.pid, "SIGCONT");
  }
  await live(p, 20000);
});

test("the phone comes back by itself when the computer restarts", async () => {
  const p = await connected();
  await host.stop("SIGKILL");
  await p.getByText("Reconnecting").waitFor({ timeout: 6000 });
  const kept = await keptPicture(p);
  assert.ok(kept, "the last picture stays while reconnecting");
  await host.start();
  const t = Date.now();
  await live(p, 20000);
  console.log(`# back ${Date.now() - t} ms after the computer did`);
});

test("hiding the page stops the video and returning restores it", async () => {
  const p = await connected();
  const hide = (h) => p.evaluate((h) => {
    Object.defineProperty(document, "hidden", { value: h, configurable: true });
    document.dispatchEvent(new Event("visibilitychange"));
  }, h);
  await hide(true);
  for (let i = 0; i < 40 && (await host.state()).sessions[0]?.viewing; i++) await sleep(50);
  assert.equal((await host.state()).sessions[0].viewing, false);
  await hide(false);
  await live(p);
});

test("switching display changes the picture in place", async () => {
  const p = await connected();
  await p.getByRole("button", { name: "Devices" }).click();
  await p.getByRole("button", { name: "Display 2" }).or(p.getByRole("button", { name: "Test 2" })).click();
  await sleep(700);
  await live(p);
  assert.equal(await p.evaluate(() => window.pcs.length), 1, "no renegotiation");
});

test("files arrive whole, never overwrite, and leave nothing behind when cut", async () => {
  const token = await host.pairToken();
  const send = (body, opts = {}) => fetch(BASE + "/api/files?name=" + encodeURIComponent("../note.txt"), { method: "POST", headers: { authorization: `Bearer ${token}` }, body, ...opts });
  assert.equal((await (await send("one")).json()).saved, "note.txt");
  assert.equal((await (await send("two")).json()).saved, "note (2).txt");
  const dir = join(host.dir, "files");
  assert.equal(readFileSync(join(dir, "note.txt"), "utf8"), "one");
  const cut = new AbortController();
  const slow = new ReadableStream({ async pull(c) { if (cut.signal.aborted) return c.close(); c.enqueue(new Uint8Array(65536)); await sleep(20); } });
  const going = send(slow, { duplex: "half", signal: cut.signal }).catch(() => {});
  await sleep(300);
  cut.abort();
  await going;
  await sleep(300);
  assert.deepEqual(readdirSync(dir).sort(), ["note (2).txt", "note.txt"]);
});

test("damaged settings are reported and left alone", async () => {
  await host.stop();
  const file = join(host.dir, "tandem.json");
  writeFileSync(file, "{broken");
  await assert.rejects(new Host().start.call(Object.assign(Object.create(Host.prototype), { dir: host.dir })), /damaged/);
  assert.equal(readFileSync(file, "utf8"), "{broken");
  assert.ok(existsSync(file));
});

test("the app's own window finds another device, pairs and opens it", async () => {
  const p = await phone(b);
  const { digits } = await host.code({ view: true });
  await p.goto(`${BASE}/#local=${host.token}`);
  await p.getByRole("button", { name: "Other devices" }).click();
  await p.getByRole("button", { name: "Type its name instead" }).click();
  await p.getByRole("textbox").fill("localhost");
  await p.getByRole("button", { name: "Find it" }).click();
  await p.getByRole("button", { name: "I have a code" }).click();
  await p.getByLabel("Six-digit code").fill(digits);
  await p.getByRole("button", { name: "Connect" }).click();
  // The app catches this address and opens a window; a browser simply goes there.
  await p.waitForURL(/\/window/);
  const id = await p.evaluate(() => JSON.parse(localStorage.getItem("tandem.computers"))[0].id);
  // A device's window never holds the settings key.
  await p.evaluate(() => sessionStorage.clear());
  await p.goto(`${BASE}/#view=${id}`);
  await p.waitForFunction(() => document.querySelector("video")?.videoWidth > 64);
  assert.equal(await p.title(), (await host.state()).name);
  assert.equal(await p.getByText("This computer").count(), 0);
  await p.context().close();
});

test("a computer with a mouse gets a desktop viewer, not the phone's", async () => {
  const c = await b.newContext({ viewport: { width: 1200, height: 760 } }), p = await c.newPage();
  const sent = [];
  await p.addInitScript(() => { window.sent = []; RTCDataChannel.prototype.send = function (d) { window.sent.push(JSON.parse(d)); }; });
  await p.goto(`${BASE}/#${(await host.code(ALL)).url.split("#")[1]}`);
  await p.waitForFunction(() => document.querySelector("video:not(.waiting)")?.videoWidth > 64);
  for (const name of ["Type", "More"]) assert.equal(await p.getByRole("button", { name, exact: true }).count(), 0, name);
  const box = await p.locator("video").boundingBox();
  await p.mouse.click(box.x + box.width / 4, box.y + box.height / 2);
  await p.mouse.wheel(0, 120);
  await p.getByRole("button", { name: "Options" }).click();
  assert.equal(await p.getByText("Use as a trackpad").count(), 0);
  await p.getByRole("button", { name: "Done" }).click();
  await p.locator("dialog").waitFor({ state: "detached" });
  // After using the bar, keys belong to the other screen, not to the button last pressed.
  await p.keyboard.press("Space");
  assert.equal(await p.getByRole("dialog").count(), 0);
  sent.push(...await p.evaluate(() => window.sent));
  const down = sent.find((e) => e.k === "down");
  assert.ok(Math.abs(down.x - 0.25) < 0.01 && Math.abs(down.y - 0.5) < 0.01, JSON.stringify(down));
  assert.ok(sent.some((e) => e.k === "scroll" && e.dy === 120));
  assert.deepEqual(sent.filter((e) => e.k === "key").map((e) => [e.c, e.d]), [["Space", true], ["Space", false]]);
  await p.getByRole("button", { name: "Full screen" }).click();
  await p.getByRole("button", { name: "Show controls" }).hover();
  await p.getByRole("button", { name: "Leave full screen" }).click();
  if (process.env.SHOTS) for (const [n, w] of [["wide", 1200], ["narrow", 700]]) {
    await p.setViewportSize({ width: w, height: 760 }); await p.screenshot({ path: `${process.env.SHOTS}/desk-${n}.png` });
    await p.getByRole("button", { name: "Options" }).click(); await p.screenshot({ path: `${process.env.SHOTS}/desk-${n}-options.png` }); await p.getByRole("button", { name: "Done" }).click();
  }
  await p.getByRole("button", { name: "Commands" }).click();
  await p.locator(".terminal .xterm").waitFor();
  if (process.env.SHOTS) await p.screenshot({ path: `${process.env.SHOTS}/desk-commands.png` });
  await p.getByRole("button", { name: "Disconnect" }).click();
  await p.getByRole("heading", { name: "Your devices" }).waitFor();
  await c.close();
});

test("a device asking to join is seen from the app's other side", async () => {
  const p = await phone(b);
  let asking = false, answered;
  await p.route("**/api/admin/state*", async (r) => {
    // The page waits here for news, so the news has to be what ends the wait.
    while (!asking && !r.request().url().endsWith("since=0")) await sleep(50);
    const now = await host.state();
    await r.fulfill({ json: { ...now, version: now.version + 1, requests: asking && !answered ? [{ id: "r", name: "pixel-9" }] : [] } }).catch(() => {});
  });
  await p.route("**/api/admin/do", (r) => { answered = r.request().postDataJSON(); return r.fulfill({ json: { ok: true } }); });
  await p.goto(`${BASE}/#local=${host.token}`);
  await p.getByRole("button", { name: "Other devices" }).click();
  asking = true;
  await p.getByRole("heading", { name: "Let pixel-9 use this computer?" }).waitFor();
  await p.getByRole("button", { name: "Don’t allow" }).click();
  while (!answered) await sleep(20);
  assert.deepEqual(answered, { do: "deny", request: "r" });
  await p.context().close();
});

test("the app's own window checks GitHub only on request and retries offline", async () => {
  const p = await phone(b);
  let checks = 0;
  await p.route("https://api.github.com/repos/SrihariPHS/Tandem/releases/latest", (r) => {
    checks++;
    assert.equal(r.request().headers().referer, undefined);
    assert.equal(r.request().headers().authorization, undefined);
    return checks === 1 ? r.abort() : r.fulfill({ json: { tag_name: "v99.1.0" } });
  });
  await p.goto(`${BASE}/#local=${host.token}`);
  const check = p.getByRole("button", { name: "Check for updates" });
  await check.waitFor();
  assert.equal(checks, 0);
  await check.click();
  await p.getByText("Browse releases").waitFor();
  await p.getByRole("button", { name: "Check again" }).click();
  const link = p.getByRole("link", { name: "Get Tandem 99.1.0 on GitHub" });
  assert.equal(await link.getAttribute("href"), "https://github.com/SrihariPHS/Tandem/releases/tag/v99.1.0");
  await p.close();
});

test("the app's own window puts Connect first for linked devices", async () => {
  const p = await phone(b);
  const peer = { id: "remote", addr: "localhost", name: "Studio Mac", os: "macOS", linked: true, online: true, tandem: true };
  const now = await host.state();
  await p.route("**/api/admin/state*since=0", r => r.fulfill({ json: { ...now, links: [peer] } }));
  await p.route("**/api/devices", r => r.fulfill({ json: { devices: [{ ...peer, id: "me", here: true, addr: "100.90.1.1", name: "Local Mac" }, peer, { ...peer, id: "phone", name: "Phone", addr: "100.90.1.2", online: false, tandem: false }] } }));
  await p.route("**/api/hello", r => r.fulfill({ json: peer }));
  await p.route("**/api/pair", r => r.fulfill({ json: { status: "allowed", token: "test-token" } }));
  await p.goto(`${BASE}/#local=${host.token}`);
  const connect = p.getByRole("button", { name: /Studio Mac.*Connect/ });
  await connect.waitFor({timeout:5000});
  assert.equal(await p.getByText("Local Mac", {exact:true}).count(), 1);
  await p.getByRole("button", { name: /Local Mac.*This device.*Settings/ }).click();
  await p.getByText("Manage device access").waitFor();
  await p.getByRole("button", { name: "Other devices" }).click();
  assert.ok(await p.getByRole("button", { name: /Phone.*Offline/ }).isDisabled());
  assert.equal(await p.getByRole("button", { name: "Unlink" }).count(), 0);
  await connect.click();
  await p.waitForURL(/\/window#view=remote/, { timeout: 5000 });
  await p.context().close();
});
