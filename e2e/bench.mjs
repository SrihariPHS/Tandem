// Real numbers from a real browser. Host and viewer share a machine, so this
// covers capture hand-off, encode, transport, decode and display, not radio time.
import { browser, cpuSeconds, Host, live, phone, rssMb, BASE, sleep } from "./harness.mjs";

const q = (a, p) => a.toSorted((x, y) => x - y)[Math.floor((a.length - 1) * p)];
const kind = process.argv[2] ?? "chrome";
const host = await new Host().start();
const b = await browser(kind);
const out = { viewer: kind };
try {
  await sleep(1500);
  let c0 = cpuSeconds(host.pid);
  await sleep(10_000);
  out.idle = { cpuPercent: +((cpuSeconds(host.pid) - c0) * 10).toFixed(2), memoryMb: +rssMb(host.pid).toFixed(1) };

  const p = await phone(b);
  const { url } = await host.code();
  let t = Date.now();
  await p.goto(`${BASE}/#${url.split("#")[1]}`);
  await live(p);
  out.firstTimeToPictureMs = Date.now() - t;
  const reopen = [];
  for (let i = 0; i < 5; i++) {
    await p.goto(BASE + "/");
    t = Date.now();
    await p.locator(".device").first().click();
    await live(p);
    reopen.push(Date.now() - t);
  }
  out.tapToPictureMs = { median: q(reopen, 0.5), worst: Math.max(...reopen) };

  await sleep(3000);
  c0 = cpuSeconds(host.pid);
  const run = await p.evaluate(async () => {
    const v = document.querySelector("video"), delays = [], gaps = [];
    let last = 0;
    const stats = async () => [...(await window.pcs.at(-1).getStats()).values()].find((s) => s.type === "inbound-rtp" && s.kind === "video");
    const h0 = await window.hostStats(), a = await stats(), end = performance.now() + 15000;
    await new Promise((done) => {
      const f = (now) => { delays.push(window.readDelay()); if (last) gaps.push(now - last); last = now; performance.now() < end ? v.requestVideoFrameCallback(f) : done(); };
      v.requestVideoFrameCallback(f);
    });
    const z = await stats(), h = await window.hostStats();
    const per = (k) => +((h[k] - h0[k]) / 15).toFixed(1);
    const host = { encoder: h.encoder, hardware: h.hardware, drawnFps: per('drawn'), acceptedFps: per('accepted'), encodedFps: per('encoded'), encodeMs: +(((h.encodeSeconds - h0.encodeSeconds) / (h.encoded - h0.encoded)) * 1000).toFixed(1), qp: +((h.qpSum - h0.qpSum) / (h.encoded - h0.encoded)).toFixed(0), targetKbps: h.targetKbps, limitedBy: h.limitedBy };
    return { host, delays, gaps, kbps: ((z.bytesReceived - a.bytesReceived) * 8) / 15000, fps: (z.framesDecoded - a.framesDecoded) / 15, lost: z.packetsLost, size: `${z.frameWidth}x${z.frameHeight}`, decoder: z.decoderImplementation };
  });
  out.busy = {
    size: run.size, decoder: run.decoder, fps: +run.fps.toFixed(1), mbps: +(run.kbps / 1000).toFixed(2), delayMs: { median: q(run.delays, 0.5), p95: q(run.delays, 0.95) },
    frameGapMs: { median: +q(run.gaps, 0.5).toFixed(1), p99: +q(run.gaps, 0.99).toFixed(1) }, hostCpuPercent: +(((cpuSeconds(host.pid) - c0) / 15) * 100).toFixed(1), hostMemoryMb: +rssMb(host.pid).toFixed(0),
  };
  out.host = run.host;
  await p.close();
  await sleep(3000);
  c0 = cpuSeconds(host.pid);
  await sleep(5000);
  out.afterwards = { cpuPercent: +(((cpuSeconds(host.pid) - c0) / 5) * 100).toFixed(2), memoryMb: +rssMb(host.pid).toFixed(1) };
} finally {
  await b.close();
  await host.destroy();
}
console.log(JSON.stringify(out, null, 1));
