import { afterEach, beforeEach, expect, it, vi } from "vitest";

class FakeSocket {
  static OPEN = 1;
  static all: FakeSocket[] = [];
  readyState = 1;
  sent: any[] = [];
  binaryType = "";
  onopen?: () => void;
  onmessage?: (e: { data: string }) => void;
  onclose?: (e: { code: number; reason: string }) => void;
  /** Whether the far end still answers. */
  answers = true;
  constructor() { FakeSocket.all.push(this); }
  send(d: string) {
    const m = JSON.parse(d);
    this.sent.push(m);
    if (this.answers && m.t === "ping") setTimeout(() => this.hear({ t: "pong", n: m.n }), 300);
  }
  hear(m: object) { this.onmessage?.({ data: JSON.stringify(m) }); }
  close() { this.readyState = 3; }
}

beforeEach(() => {
  vi.useFakeTimers();
  vi.resetModules();
  FakeSocket.all = [];
  vi.stubGlobal("WebSocket", FakeSocket);
  vi.stubGlobal("document", { hidden: false, addEventListener() {} });
  vi.stubGlobal("addEventListener", () => {});
  vi.stubGlobal("localStorage", { getItem: () => null, setItem() {}, removeItem() {} });
  vi.stubGlobal("location", { protocol: "http:", host: "100.64.0.1:48800", hostname: "100.64.0.1", port: "48800" });
});
afterEach(() => { vi.useRealTimers(); vi.unstubAllGlobals(); });

const start = async () => {
  const { Connection } = await import("./connection.svelte");
  const c = new Connection({ id: "a", name: "Mac", addr: "100.64.0.1:48800", token: "t" } as any);
  const s = FakeSocket.all[0]!;
  s.onopen?.();
  s.hear({ t: "hello", name: "Mac", os: "macos" });
  return { c, s };
};

it("starts again when a connection goes silent without closing", async () => {
  const { c, s } = await start();
  expect(c.status).toBe("ready");
  s.answers = false;
  await vi.advanceTimersByTimeAsync(15_100);
  expect(FakeSocket.all.length).toBe(2);
});

it("asks a struggling device to do less, and remembers", async () => {
  const kept: Record<string, string> = {};
  vi.stubGlobal("localStorage", { getItem: (k: string) => kept[k] ?? null, setItem: (k: string, v: string) => (kept[k] = v) });
  const report = { type: "inbound-rtp", kind: "video", framesDropped: 0, framesDecoded: 0 };
  let pc: any;
  vi.stubGlobal("RTCPeerConnection", class {
    connectionState = "connected";
    localDescription = { sdp: "" };
    onconnectionstatechange?: () => void;
    constructor() { pc = this; }
    addTransceiver() { return { receiver: {} }; }
    createDataChannel() { return {}; }
    async setLocalDescription() {}
    async getStats() { return new Map([["v", { ...report }]]); }
    close() {}
  });
  const { c, s } = await start();
  s.hear({ t: "state", screenAllowed: true, inputAllowed: true, permissions: { view: true }, displays: [], terminals: [] });
  c.watch({ maxEdge: 1920, fps: 60, kbps: 20_000 });
  await vi.advanceTimersByTimeAsync(10);
  pc.onconnectionstatechange();
  const asked = () => s.sent.filter((m) => m.t === "quality").at(-1);
  expect(asked().fps).toBe(60);
  report.framesDecoded = 60;
  await vi.advanceTimersByTimeAsync(3000);
  expect(asked().fps).toBe(60);
  for (let i = 0; i < 3; i++) { report.framesDropped += 40; report.framesDecoded += 10; await vi.advanceTimersByTimeAsync(1000); }
  expect(asked().fps).toBe(30);
  expect(kept["tandem.strain"]).toBe("1");
});

it("leaves a slow but living connection alone", async () => {
  await start();
  await vi.advanceTimersByTimeAsync(120_000);
  expect(FakeSocket.all.length).toBe(1);
});

it("does not count the black before someone picks a screen as the picture", async () => {
  const { c, s } = await start();
  s.hear({ t: "answer", sdp: "", display: 0, waits: true });
  expect(c.picture).toBe(false);
  s.hear({ t: "picture" });
  expect(c.picture).toBe(true);
});

it.each(["127.0.0.1", "localhost", "::1", "[::1]"])("keeps local grants on %s and skips unchanged discovery writes", async (addr) => {
  const { paired } = await import("./paired.svelte");
  const save = vi.spyOn(localStorage, "setItem");
  const local = { id: "local", addr, token: "t", name: "Mac", os: "macos", lastUsed: 0 };
  paired.put(local);
  paired.change(local.id, { addr: "100.64.0.2", name: "Mac" });
  expect(paired.get(local.id)?.addr).toBe(local.addr);
  expect(save).toHaveBeenCalledTimes(1);
  paired.put({ ...local, id: "remote", addr: "100.64.0.3" });
  paired.change("remote", { addr: "100.64.0.4" });
  expect(paired.get("remote")?.addr).toBe("100.64.0.4");
});
