import { beforeEach, describe, expect, it, vi } from "vitest";
import { Gestures, clampView, layout } from "./gestures";
import { eventsFor, RealKeys, terminalBytes, textChange } from "./keys";
import type { InputEvent } from "./types";

describe("a real keyboard", () => {
  const key = (code: string, metaKey = false) => ({ code, metaKey });
  it("never leaves a shortcut's letter held, though macOS hides it coming up", () => {
    const k = new RealKeys();
    const sent = [...k.key(key("MetaLeft", true), true), ...k.key(key("KeyC", true), true), ...k.key(key("MetaLeft"), false)];
    expect(sent.map((e) => e.k === "key" && `${e.c}${e.d ? "+" : "-"}`)).toEqual(["MetaLeft+", "KeyC+", "KeyC-", "MetaLeft-"]);
    expect(k.release()).toEqual([]);
  });
  it("lets go of a letter that was down before the shortcut", () => {
    const k = new RealKeys();
    k.key(key("KeyA"), true); k.key(key("MetaLeft", true), true);
    expect(k.key(key("MetaLeft"), false)).toEqual([{ k: "key", c: "KeyA", d: false }, { k: "key", c: "MetaLeft", d: false }]);
  });
  it("lets go of everything when another window takes over", () => {
    const k = new RealKeys();
    k.key(key("MetaLeft", true), true); k.key(key("ShiftLeft", true), true);
    expect(k.release().map((e) => e.k === "key" && e.c)).toEqual(["MetaLeft", "ShiftLeft"]);
    // Its late release is then nothing new.
    expect(k.key(key("MetaLeft"), false)).toEqual([]);
  });
});

describe("touching a phone", () => {
  const start = () => {
    const sent: InputEvent[] = [];
    const g = new Gestures((e) => sent.push(e), () => {});
    Object.assign(g, { mode: "direct", box: { width: 100, height: 200 }, picture: { width: 100, height: 200 } });
    return { g, sent, kinds: () => sent.map((e) => e.k) };
  };
  it("passes one finger straight through", () => {
    const { g, sent, kinds } = start();
    g.down(1, 50, 150); g.move(1, 50, 100); g.move(1, 50, 50); g.up(1);
    expect(kinds()).toEqual(["down", "move", "move", "up"]);
    expect(sent.at(-1)).toMatchObject({ x: 0.5, y: 0.25 });
  });
  it("lifts that finger when a second one starts to zoom", () => {
    const { g, kinds } = start();
    g.down(1, 40, 100); g.down(2, 70, 100); g.move(2, 90, 100); g.up(2); g.up(1);
    expect(kinds()).toEqual(["down", "up"]);
    expect(g.view.zoom).toBeGreaterThan(1);
  });
});

describe("typing", () => {
  it("follows autocorrect replacing a word", () => {
    expect(textChange("teh", "the ")).toEqual({ erase: 2, insert: "he " });
  });
  it("counts an emoji as one character", () => {
    expect(textChange("a👍", "a")).toEqual({ erase: 1, insert: "" });
  });
  it("sends a shortcut as keys, and words as text", () => {
    expect(eventsFor({ erase: 0, insert: "c" }, ["MetaLeft"]).map((e) => e.k)).toEqual(["key", "key", "key", "key"]);
    expect(eventsFor({ erase: 0, insert: "héllo" }, [])).toEqual([{ k: "text", s: "héllo" }]);
    expect(eventsFor({ erase: 0, insert: "ls\n" }, [])[1]).toEqual({ k: "key", c: "Enter", d: true });
  });
  it("makes control characters for terminals", () => {
    expect(terminalBytes("KeyC", ["ControlLeft"])).toBe("\x03");
    expect(terminalBytes("ArrowUp", [])).toBe("\x1b[A");
  });
});

describe("gestures", () => {
  let sent: InputEvent[], g: Gestures;
  beforeEach(() => {
    vi.useFakeTimers();
    sent = [];
    g = new Gestures((e) => sent.push(e), () => {});
    g.box = { width: 400, height: 800 };
    g.picture = { width: 1600, height: 900 };
  });
  const kinds = () => sent.map((e) => e.k + ("b" in e ? e.b : ""));

  it("taps where the finger lands", () => {
    g.down(1, 200, 400, 0);
    g.up(1, 80);
    expect(sent).toEqual([{ k: "down", b: 0, x: 0.5, y: 0.5 }, { k: "up", b: 0, x: 0.5, y: 0.5 }]);
  });
  it("scrolls with one finger when nothing is left to pan", () => {
    g.down(1, 200, 400, 0);
    g.move(1, 200, 360);
    g.up(1, 100);
    expect(kinds()).toEqual(["scroll"]);
    expect(sent[0]).toMatchObject({ dy: 56 });
  });
  it("pans a zoomed picture first, then scrolls at its edge", () => {
    g.setView({ zoom: 8, x: 0, y: 0 });
    g.down(1, 200, 400, 0);
    g.move(1, 200, 350);
    expect(sent).toEqual([]);
    expect(g.view.y).toBe(-50);
    g.move(1, 200, -2000);
    expect(kinds()).toEqual(["scroll"]);
  });
  it("right-clicks after a hold, and drags if the finger moves", () => {
    g.down(1, 200, 400, 0);
    vi.advanceTimersByTime(500);
    g.up(1, 500);
    expect(kinds()).toEqual(["down2", "up2"]);
    sent.length = 0;
    g.down(1, 200, 400, 2000);
    vi.advanceTimersByTime(500);
    g.move(1, 260, 400);
    g.up(1, 2600);
    expect(kinds()).toEqual(["down0", "move", "up0"]);
  });
  it("lets go of a drag when a gesture is cancelled", () => {
    g.down(1, 200, 400, 0);
    vi.advanceTimersByTime(500);
    g.move(1, 260, 400);
    g.cancel();
    expect(kinds().at(-1)).toBe("up0");
  });
  it("right-clicks with two fingers and never clicks after a pinch", () => {
    g.down(1, 150, 400, 0); g.down(2, 250, 400, 10); g.up(1, 90); g.up(2, 100);
    expect(kinds()).toEqual(["down2", "up2"]);
    sent.length = 0;
    g.down(1, 150, 400, 1000); g.down(2, 250, 400, 1010); g.move(2, 350, 400); g.up(1, 1100); g.up(2, 1110);
    expect(g.view.zoom).toBeCloseTo(2);
    expect(kinds().filter((k) => k.startsWith("down"))).toEqual([]);
  });
  it("moves the pointer without clicking in trackpad mode", () => {
    g.mode = "trackpad";
    g.down(1, 10, 10, 0); g.move(1, 60, 10); g.up(1, 100);
    expect(kinds()).toEqual(["move"]);
    expect(g.cursor.x).toBeGreaterThan(0.5);
  });
  it("zooms about the fingers and never shows past the edge", () => {
    const before = g.at(300, 400);
    g.zoomAt(300, 400, 3);
    expect(g.at(300, 400).x).toBeCloseTo(before.x);
    expect(clampView(g.box, g.picture, { zoom: 1, x: 500, y: 0 })).toEqual({ zoom: 1, x: 0, y: 0 });
    expect(layout(g.box, g.picture, { zoom: 1, x: 0, y: 0 }).width).toBe(400);
  });
});
