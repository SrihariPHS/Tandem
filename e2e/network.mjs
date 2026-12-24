// How Tandem copes with bad networks. Linux only, on a disposable machine: it
// shapes the loopback interface with netem, so it needs root through sudo.
import { execFileSync } from "node:child_process";
import { BASE, browser, Host, live, phone, sleep } from "./harness.mjs";

const net = (...rule) => execFileSync("sudo", rule.length ? ["tc", "qdisc", "replace", "dev", "lo", "root", "netem", "limit", "200", ...rule] : ["tc", "qdisc", "del", "dev", "lo", "root"], { stdio: ["ignore", "ignore", "inherit"] });
const q = (a, p) => a.toSorted((x, y) => x - y)[Math.floor((a.length - 1) * p)];
// Delay is one way, so a round trip takes twice as long.
const profiles = {
  "good wifi": ["delay", "4ms", "2ms", "rate", "60mbit"],
  "phone signal": ["delay", "35ms", "8ms", "loss", "1%", "rate", "8mbit"],
  "poor signal": ["delay", "90ms", "20ms", "loss", "3%", "rate", "1500kbit"],
};
const limits = { "good wifi": [15, 300], "phone signal": [12, 600], "poor signal": [4, 1500] };

execFileSync("sudo", ["ip", "link", "set", "lo", "mtu", "1500"]);
const host = await new Host().start();
const b = await browser();
const out = {}, bad = [];
try {
  const p = await phone(b);
  const { url } = await host.code();
  await p.goto(`${BASE}/#${url.split("#")[1]}`);
  await live(p);
  for (const [name, rule] of Object.entries(profiles)) {
    net(...rule);
    await p.goto(BASE + "/");
    const t = Date.now();
    await p.locator(".device").first().click();
    await live(p, 30000);
    const opened = Date.now() - t;
    console.error(name, "opening:", (await p.evaluate(() => window.marks.map(([what, at], i, all) => `${what} ${at - all[0][1]}`))).join(", "), "picture", opened);
    await sleep(6000);
    const r = await p.evaluate(async () => {
      const v = document.querySelector("video"), delays = [], stats = async () => [...(await window.pcs.at(-1).getStats()).values()].find((s) => s.type === "inbound-rtp" && s.kind === "video");
      const a = await stats(), end = performance.now() + 10000;
      await new Promise((done) => { const f = () => { delays.push(window.readDelay()); performance.now() < end ? v.requestVideoFrameCallback(f) : done(); }; v.requestVideoFrameCallback(f); setTimeout(done, 12000); });
      const z = await stats();
      return { delays, fps: (z.framesDecoded - a.framesDecoded) / 10, mbps: ((z.bytesReceived - a.bytesReceived) * 8) / 1e7, frozen: z.totalFreezesDuration - a.totalFreezesDuration, size: `${z.frameWidth}x${z.frameHeight}` };
    });
    const m = out[name] = { openMs: opened, fps: +r.fps.toFixed(1), mbps: +r.mbps.toFixed(2), delayMs: { median: q(r.delays, 0.5), p95: q(r.delays, 0.95) }, frozenSeconds: +r.frozen.toFixed(2), size: r.size };
    const [fps, delay] = limits[name];
    if (m.fps < fps || m.delayMs.p95 > delay) bad.push(`${name}: wanted at least ${fps} fps within ${delay} ms`);
    console.error(name, JSON.stringify(m));
  }

  // Nothing is closed when a signal disappears; everything just goes quiet.
  net("delay", "35ms");
  await sleep(1000);
  net("loss", "100%");
  await sleep(20000);
  net("delay", "35ms");
  const t = Date.now();
  await live(p, 30000);
  out["picture back after 20 s without signal"] = Date.now() - t;

  if (p.errors.length) bad.push("page errors: " + p.errors.join("; "));
  if (out["picture back after 20 s without signal"] > 8000) bad.push("too slow to come back");
} finally {
  try { net(); } catch {}
  await b.close();
  await host.destroy();
}
console.log(JSON.stringify(out, null, 1));
if (bad.length) { console.error(bad.join("\n")); process.exit(1); }
