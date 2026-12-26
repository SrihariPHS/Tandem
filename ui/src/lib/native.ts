/**
 * What the phone apps add to the page. In a browser every call quietly does
 * nothing, or uses the browser's own version.
 */
export const updateSettings = () => tell({ do: "updates" });
type Ask = { do: "updates" } | { do: "scan" } | { do: "share" } | { do: "awake"; on: boolean } | { do: "bars"; dark: boolean } | { do: "tap" } | { do: "copy"; text: string } | { do: "appInfo" };

const ios = (window as any).webkit?.messageHandlers?.tandem as { postMessage(m: Ask): Promise<unknown> } | undefined;
const android = (window as any).TandemShell as { postMessage(m: string): void; onmessage: ((e: MessageEvent) => void) | null } | undefined;

let answer: ((v: string | null) => void) | undefined;
if (android) android.onmessage = (e) => { answer?.(e.data || null); answer = undefined; };

export const inApp = !!(ios || android);

const tell = (m: Ask) => {
  if (ios) ios.postMessage(m).catch(() => {});
  else android?.postMessage(JSON.stringify(m));
};

export const keepAwake = (on: boolean) => tell({ do: "awake", on });
/** Android needs telling which colour its clock and battery icons should be. */
export const bars = (dark: boolean) => android?.postMessage(JSON.stringify({ do: "bars", dark } satisfies Ask));
export const tap = () => (inApp ? tell({ do: "tap" }) : navigator.vibrate?.(12));

export async function scan(): Promise<string | null> {
  if (ios) return ((await ios.postMessage({ do: "scan" }).catch(() => null)) as string | null) ?? null;
  return android ? asked({ do: "scan" }) : null;
}

const asked = (m: Ask) => new Promise<string | null>((r) => { answer = r; tell(m); });

/** Only Android lets an app show the phone's own screen and touch it. */
export const canShare = !!android;
/** Starts this phone's host. Its page then works like a computer's own window. */
export const share = () => asked({ do: "share" });

/** Opens Android's own page about this app. */
export const appInfo = () => tell({ do: "appInfo" });

/** Reads "http://computer:48800/#pair=secret" from a scanned code. */
export function parseCode(text: string): { addr: string; code: string } | undefined {
  try {
    const url = new URL(text);
    const code = new URLSearchParams(url.hash.slice(1)).get("pair");
    if (url.protocol === "http:" && url.port === "48800" && code) return { addr: url.hostname.replace(/^\[|\]$/g, ""), code };
  } catch {}
  return undefined;
}

/** Copies on plain-http pages too, where the modern clipboard is unavailable. */
export function copyText(text: string, from: HTMLTextAreaElement): boolean {
  if (inApp) { tell({ do: "copy", text }); return true; }
  from.select();
  return document.execCommand("copy");
}
