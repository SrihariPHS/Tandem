// Exercise the real upload endpoint and verify every byte outside the timed region.
import { BASE, Host } from "./harness.mjs";
import { readFileSync, unlinkSync } from "node:fs";
import { join } from "node:path";
import assert from "node:assert/strict";

const host = await new Host().start();
try {
  const token = await host.pairToken();
  const body = Buffer.alloc(32 * 1024 * 1024 + 17, "Tandem");
  const times = [];
  for (let i = 0; i < 8; i++) {
    const start = performance.now();
    const r = await fetch(BASE + "/api/files?name=bench.bin", {
      method: "POST", headers: { authorization: `Bearer ${token}` }, body,
    });
    assert.equal(r.status, 200);
    const { saved } = await r.json();
    if (i) times.push(performance.now() - start);
    const path = join(host.dir, "files", saved);
    assert.ok(body.equals(readFileSync(path)));
    unlinkSync(path);
  }
  console.log({ medianMs: times.toSorted((a, b) => a - b)[3], times });
} finally {
  await host.destroy();
}
