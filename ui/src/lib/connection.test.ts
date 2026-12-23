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
  vi.stubGlobal("localStorage", { getItem: () => null, setItem() {} });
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

it("leaves a slow but living connection alone", async () => {
  await start();
  await vi.advanceTimersByTimeAsync(120_000);
  expect(FakeSocket.all.length).toBe(1);
});
