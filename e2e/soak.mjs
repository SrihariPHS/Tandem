// One long session: does anything grow, slow down or drop? MINUTES=25 node soak.mjs
import { Host, browser, phone, BASE, live, sleep, cpuSeconds, rssMb, ALL } from "./harness.mjs";
const minutes = Number(process.env.MINUTES ?? 25);
const host = await new Host().start(), b = await browser(process.env.BROWSER);
const p = await phone(b), { digits } = await host.code(ALL);
await p.goto(BASE + "/");
await p.getByText("I have a code").click();
await p.getByLabel("Six-digit code").fill(digits);
await p.keyboard.press("Enter");
await live(p, 30000);
const frames = () => p.evaluate(async () => [...(await window.pcs.at(-1).getStats()).values()].find((x) => x.type === "inbound-rtp")?.framesDecoded ?? 0);
console.log("minute  fps  delay ms  host cpu %  host MB  page MB  connections");
let f = await frames(), c = cpuSeconds(host.pid), t = Date.now();
for (let m = 1; m <= minutes; m++) {
  await sleep(60000);
  const delays = [];
  for (let i = 0; i < 20; i++) { delays.push(await p.evaluate(() => window.readDelay())); await sleep(37); }
  const f2 = await frames(), c2 = cpuSeconds(host.pid), t2 = Date.now(), s = (t2 - t) / 1000;
  const heap = await p.evaluate(() => Math.round((performance.memory?.usedJSHeapSize ?? 0) / 1048576));
  console.log(String(m).padStart(6), ((f2 - f) / s).toFixed(1), delays.sort((x, y) => x - y)[10], ((c2 - c) / s * 100).toFixed(1), rssMb(host.pid).toFixed(1), heap, await p.evaluate(() => window.pcs.length));
  [f, c, t] = [f2, c2, t2];
}
console.log("page errors", p.errors);
await b.close();
await host.destroy();
