import type { Listed, Paired } from "./types";

export const PORT = 48800;

/** A problem worth showing a person, already in plain words. */
export class Problem extends Error {
  constructor(message: string, readonly code: string) { super(message); }
}

const urlHost = (addr: string) => (addr.includes(":") && !addr.startsWith("[") ? `[${addr}]` : addr);
const port = location.protocol === "http:" && location.port ? location.port : String(PORT);
export const base = (addr: string) => `http://${urlHost(addr)}:${port}`;
export const socketUrl = (addr: string) => `ws://${urlHost(addr)}:${port}/api/session`;

export async function call<T>(addr: string, path: string, options: { method?: string; body?: unknown; token?: string; signal?: AbortSignal } = {}): Promise<T> {
  let r: Response;
  try {
    r = await fetch(base(addr) + path, {
      method: options.method ?? (options.body === undefined ? "GET" : "POST"),
      headers: {
        ...(options.body === undefined ? {} : { "Content-Type": "application/json" }),
        ...(options.token ? { Authorization: `Bearer ${options.token}` } : {}),
      },
      ...(options.body === undefined ? {} : { body: JSON.stringify(options.body) }),
      signal: options.signal ?? AbortSignal.timeout(35_000),
    });
  } catch (e) {
    if (options.signal?.aborted) throw e;
    throw new Problem("Can’t reach that device. Check that it’s awake and that Tailscale is on for both devices.", "unreachable");
  }
  const reply = await r.json().catch(() => ({}));
  if (!r.ok) throw new Problem(reply.message ?? "That device couldn’t do that.", reply.error ?? "failed");
  return reply as T;
}

export interface Hello { id: string; name: string; os: string; enabled: boolean }
export const hello = (addr: string) => call<Hello>(addr, "/api/hello", { signal: AbortSignal.timeout(6000) });

type PairReply = { status: "allowed"; token: string } | { status: "waiting"; ticket?: string } | { status: "denied" } | { status: "expired" };

/** Pairs with a code, or asks the person at the computer and waits for them. A linked device needs neither; `quiet` tries only that. */
export async function pair(addr: string, code: string | undefined, signal: AbortSignal, quiet = false): Promise<Paired> {
  const about = await hello(addr);
  const device = /iPhone|iPad|Android|Mac|Windows|Linux/.exec(navigator.userAgent)?.[0] ?? "Browser";
  let reply = await call<PairReply>(addr, "/api/pair", { body: { name: device, code, quiet }, signal });
  const ticket = reply.status === "waiting" ? reply.ticket : undefined;
  while (reply.status === "waiting") reply = await call<PairReply>(addr, "/api/pair/wait", { body: { ticket }, signal });
  if (reply.status === "denied") throw new Problem(`${about.name} said no.`, "denied");
  if (reply.status === "expired") throw new Problem("Nobody answered in time. Ask again when someone is there.", "expired");
  return { id: about.id, name: about.name, os: about.os, addr, token: reply.token, lastUsed: Date.now() };
}

export const listDevices = async (via: Pick<Paired, "addr" | "token">) => (await call<{ devices: Listed[] }>(via.addr, "/api/devices", { token: via.token })).devices;

export function sendFile(to: Paired, file: File, progress: (fraction: number) => void): Promise<string> {
  return new Promise((resolve, reject) => {
    // fetch cannot report upload progress.
    const x = new XMLHttpRequest();
    x.open("POST", `${base(to.addr)}/api/files?name=${encodeURIComponent(file.name)}`);
    x.setRequestHeader("Authorization", `Bearer ${to.token}`);
    x.upload.onprogress = (e) => e.lengthComputable && progress(e.loaded / e.total);
    x.onload = () => {
      const r = JSON.parse(x.responseText || "{}");
      if (x.status === 200) resolve(r.saved);
      else reject(new Problem(r.message ?? "The file didn’t arrive.", "failed"));
    };
    x.onerror = () => reject(new Problem("The connection dropped before the file finished. Try again.", "unreachable"));
    x.send(file);
  });
}
