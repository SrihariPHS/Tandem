import { expect, it, vi } from "vitest";
import { available, checkUpdate } from "./updates";

it("compares stable versions numerically without offering downgrades", () => {
  expect(available("v2.0.10", "2.0.9")).toBe("v2.0.10");
  expect(available("v2.1.0", "2.0.9")).toBe("v2.1.0");
  expect(available("v2.0.1", "2.0.1")).toBeNull();
  expect(available("v1.9.9", "2.0.1")).toBeNull();
});
it("rejects unexpected release links and previews", () => {
  for (const tag of [undefined, "v2.0.2-preview", "v3.0.0/../../other"]) expect(() => available(tag, "2.0.1")).toThrow();
});
it("does not report a failed check as up to date", async () => {
  const request = vi.spyOn(globalThis, "fetch").mockResolvedValue(new Response("", { status: 403 }));
  try { await expect(checkUpdate("2.0.1")).rejects.toThrow(); }
  finally { request.mockRestore(); }
});
