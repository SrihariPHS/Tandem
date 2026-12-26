import type { Listed, Paired } from "./types";

export interface Row { key: string; id?: string; name: string; os: string; addr: string; paired: boolean; linked: boolean; state: "online" | "waiting" | "offline" | "unknown"; note: string }

const note = (d: Listed) =>
  d.os === "iOS" ? "Online. Apple doesn’t let any app control it"
  : d.os === "android" ? "Online, but not sharing its screen"
  : "Online, but Tandem isn’t open there";

/** Everything you can use from here, and whether it is on. `listed` is missing until a device has answered. */
export function rows(paired: Paired[], listed: Listed[] | undefined, looking: boolean, local: boolean): Row[] {
  const find = (id: string | undefined, addr: string) => listed?.find((d) => (id && d.id === id) || d.addr === addr);
  const about = (d: Listed | undefined): Pick<Row, "state" | "note" | "linked"> => ({
    linked: !!d?.linked,
    ...(!listed ? { state: "unknown" as const, note: looking ? "Checking" : "Can’t tell. Check that Tailscale is on here" }
      : !d?.online ? { state: "offline" as const, note: "Offline" }
      : d.tandem ? { state: "online" as const, note: "Online" }
      : { state: "waiting" as const, note: note(d) }),
  });
  const mine = paired.map((p) => ({ key: p.id, id: p.id, name: p.name, os: p.os, addr: p.addr, paired: true, ...about(find(p.id, p.addr)) }));
  const others = (listed ?? []).filter((d) => d.linked && !paired.some((p) => p.id === d.id || p.addr === d.addr));
  return [
    ...mine,
    ...others.map((d) => ({ key: d.addr, ...(d.id ? { id: d.id } : {}), name: d.name, os: d.os, addr: d.addr, paired: false, ...about(d) })),
  ].filter((r) => !listed?.some((d) => (d.current || (local && d.here)) && (d.addr === r.addr || (d.id && d.id === r.id))));
}
