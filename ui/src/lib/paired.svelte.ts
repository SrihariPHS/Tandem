import type { Paired } from "./types";

const KEY = "tandem.computers";

function load(): Paired[] {
  try {
    const list = JSON.parse(localStorage.getItem(KEY) ?? "[]");
    return Array.isArray(list) ? list.filter((p) => p?.id && p?.token && p?.addr) : [];
  } catch {
    return [];
  }
}

class PairedList {
  list = $state<Paired[]>(load());

  #save() { localStorage.setItem(KEY, JSON.stringify(this.list)); }
  get(id: string) { return this.list.find((p) => p.id === id); }
  put(p: Paired) {
    this.list = [p, ...this.list.filter((o) => o.id !== p.id)];
    this.#save();
  }
  /** Joins the end, so nothing already on the list moves. */
  add(p: Paired) {
    this.list = [...this.list.filter((o) => o.id !== p.id), p];
    this.#save();
  }
  change(id: string, part: Partial<Paired>) {
    const current = this.get(id);
    if (!current) return;
    // A local pairing is bound to loopback. Discovery may also report the
    // same host on Tailscale, where a local token must never be used.
    if (part.addr && ["127.0.0.1", "localhost", "::1", "[::1]"].includes(current.addr.toLowerCase())) part = { ...part, addr: current.addr };
    if ((Object.keys(part) as (keyof Paired)[]).every((key) => current[key] === part[key])) return;
    this.list = this.list.map((p) => (p.id === id ? { ...p, ...part } : p));
    this.#save();
  }
  remove(id: string) {
    this.list = this.list.filter((p) => p.id !== id);
    this.#save();
  }
}

export const paired = new PairedList();
