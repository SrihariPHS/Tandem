import { describe, expect, it } from "vitest";
import { rows } from "./devices";
import type { Listed, Paired } from "./types";

const desk: Paired = { id: "d1", name: "Desk", os: "macos", addr: "100.64.0.1", token: "t", lastUsed: 0 };
const seen = (part: Partial<Listed>): Listed => ({ name: "Desk", os: "macOS", addr: "100.64.0.1", online: true, tandem: true, ...part });
const only = (listed: Listed[] | undefined, looking = false) => rows([desk], listed, looking, false)[0];

describe("the list of devices", () => {
  it("says online or offline only when it knows", () => {
    expect(only([seen({ id: "d1" })])?.state).toBe("online");
    expect(only([seen({ online: false, tandem: false })])?.note).toBe("Offline");
    expect(only([])?.state).toBe("offline");
    expect(only(undefined, true)?.note).toBe("Checking");
    expect(only(undefined)?.state).toBe("unknown");
  });
  it("does not call a device ready when Tandem isn’t open on it", () => {
    expect(only([seen({ tandem: false })])?.state).toBe("waiting");
    expect(only([seen({ tandem: false, os: "android" })])?.note).toContain("not sharing");
  });
  it("shows linked devices that are off, once each, and never the one you’re on", () => {
    const listed = [seen({ id: "d1", linked: true }), seen({ id: "n", name: "Neo", addr: "100.64.0.2", online: false, tandem: false, linked: true }), seen({ id: "me", name: "Here", addr: "100.64.0.3", linked: true, here: true }), seen({ name: "Stranger", addr: "100.64.0.4" })];
    expect(rows([desk], listed, false, true).map((r) => [r.name, r.state])).toEqual([["Desk", "online"], ["Neo", "offline"]]);
    expect(rows([desk], listed, false, false).map((r) => r.name)).toEqual(["Desk", "Neo", "Here"]);
  });
});

it("keeps the serving Mac available and excludes this phone even with a stale address", () => {
  const listed = [seen({ id: "d1", here: true, linked: true }), seen({ id: "p", name: "Oppo", addr: "100.64.0.6", current: true, linked: true })];
  const oldPhone = { ...desk, id: "p", addr: "100.64.0.5" };
  expect(rows([desk, oldPhone], listed, false, false).map(r => r.id)).toEqual(["d1"]);
});
