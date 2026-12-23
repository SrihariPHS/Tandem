import type { InputEvent } from "./types";

/** W3C codes for characters used with modifiers, on a US layout. */
export function codeFor(char: string): string | undefined {
  if (/^[a-z]$/i.test(char)) return `Key${char.toUpperCase()}`;
  if (/^[0-9]$/.test(char)) return `Digit${char}`;
  return ({
    " ": "Space", "\n": "Enter", "\t": "Tab", "-": "Minus", "=": "Equal", "[": "BracketLeft", "]": "BracketRight", "\\": "Backslash",
    ";": "Semicolon", "'": "Quote", "`": "Backquote", ",": "Comma", ".": "Period", "/": "Slash",
  } as Record<string, string>)[char];
}

export const press = (code: string, modifiers: string[] = []): InputEvent[] => [
  ...modifiers.map((c): InputEvent => ({ k: "key", c, d: true })),
  { k: "key", c: code, d: true },
  { k: "key", c: code, d: false },
  ...modifiers.toReversed().map((c): InputEvent => ({ k: "key", c, d: false })),
];

/**
 * Phone keyboards rewrite words as you type (autocorrect, swipe, dictation), so
 * the only reliable signal is how the text field changed.
 */
export function textChange(before: string, after: string): { erase: number; insert: string } {
  const a = [...before], b = [...after];
  let same = 0;
  while (same < a.length && same < b.length && a[same] === b[same]) same++;
  return { erase: a.length - same, insert: b.slice(same).join("") };
}

export function eventsFor(change: { erase: number; insert: string }, modifiers: string[]): InputEvent[] {
  const out: InputEvent[] = [];
  for (let i = 0; i < change.erase; i++) out.push(...press("Backspace", modifiers));
  const single = [...change.insert].length === 1 ? codeFor(change.insert) : undefined;
  if (modifiers.length && single) return [...out, ...press(single, modifiers)];
  for (const part of change.insert.split(/(\n|\t)/)) {
    if (part === "\n") out.push(...press("Enter"));
    else if (part === "\t") out.push(...press("Tab"));
    else if (part) out.push({ k: "text", s: part });
  }
  return out;
}

/** The bytes a terminal expects for the same key. */
export function terminalBytes(code: string, modifiers: string[]): string {
  const plain: Record<string, string> = {
    Escape: "\x1b", Tab: "\t", Enter: "\r", Backspace: "\x7f", ArrowUp: "\x1b[A", ArrowDown: "\x1b[B", ArrowRight: "\x1b[C", ArrowLeft: "\x1b[D",
  };
  const letter = /^Key([A-Z])$/.exec(code)?.[1];
  if (letter && modifiers.includes("ControlLeft")) return String.fromCharCode(letter.charCodeAt(0) - 64);
  const base = plain[code] ?? letter?.toLowerCase() ?? "";
  return modifiers.includes("AltLeft") ? `\x1b${base}` : base;
}
