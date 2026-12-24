import type { InputEvent } from "./types";

export interface Size { width: number; height: number }
export interface View { zoom: number; x: number; y: number }
/** "direct" passes one finger straight through, for a screen made to be touched. */
export type Mode = "touch" | "trackpad" | "direct";

const TAP_MOVE = 10;
const TAP_TIME = 350;
const HOLD_TIME = 420;
export const MAX_ZOOM = 8;

/** Where the picture sits: fitted, then zoomed about its centre, then moved. */
export function layout(box: Size, picture: Size, view: View) {
  const fit = Math.min(box.width / picture.width, box.height / picture.height) || 1;
  const width = picture.width * fit * view.zoom, height = picture.height * fit * view.zoom;
  return { left: (box.width - width) / 2 + view.x, top: (box.height - height) / 2 + view.y, width, height };
}

export function clampView(box: Size, picture: Size, view: View): View {
  const zoom = Math.min(MAX_ZOOM, Math.max(1, view.zoom));
  const l = layout(box, picture, { zoom, x: 0, y: 0 });
  const mx = Math.max(0, (l.width - box.width) / 2), my = Math.max(0, (l.height - box.height) / 2);
  return { zoom, x: Math.min(mx, Math.max(-mx, view.x)), y: Math.min(my, Math.max(-my, view.y)) };
}

interface Finger { id: number; x: number; y: number; startX: number; startY: number }

/**
 * Turns fingers into pointer events. One rule in touch mode: a finger moves
 * what you see. It pans a zoomed picture and scrolls once the edge is reached.
 * Hold first to drag instead; hold and let go for a right click.
 */
export class Gestures {
  view: View = { zoom: 1, x: 0, y: 0 };
  mode: Mode = "touch";
  box: Size = { width: 1, height: 1 };
  picture: Size = { width: 16, height: 9 };
  /** The remote pointer, as a fraction of the picture. */
  cursor = { x: 0.5, y: 0.5 };

  #fingers = new Map<number, Finger>();
  #started = 0;
  #moved = false;
  #most = 0;
  #held = false;
  #dragging = false;
  #lastTap = -Infinity;
  #timer: ReturnType<typeof setTimeout> | undefined;

  constructor(private send: (e: InputEvent) => void, private changed: () => void, private onHold: () => void = () => {}) {}

  at(x: number, y: number) {
    const l = layout(this.box, this.picture, this.view);
    const unit = (v: number) => Math.min(1, Math.max(0, v));
    return { x: unit((x - l.left) / l.width), y: unit((y - l.top) / l.height) };
  }

  setView(v: View) {
    this.view = clampView(this.box, this.picture, v);
    this.changed();
  }

  /** Zooms while keeping whatever is under the point under it. */
  zoomAt(x: number, y: number, factor: number) {
    const zoom = Math.min(MAX_ZOOM, Math.max(1, this.view.zoom * factor));
    const f = zoom / this.view.zoom;
    const cx = x - this.box.width / 2, cy = y - this.box.height / 2;
    this.setView({ zoom, x: cx - (cx - this.view.x) * f, y: cy - (cy - this.view.y) * f });
  }

  #button(k: "down" | "up", b: 0 | 1 | 2) { this.send({ k, b, ...this.cursor }); }
  #click(b: 0 | 2) { this.#button("down", b); this.#button("up", b); }

  down(id: number, x: number, y: number, now = performance.now()) {
    if (!this.#fingers.size) {
      this.#started = now;
      this.#moved = this.#held = false;
      this.#most = 0;
      // Tap, then press again and move: the trackpad way to drag.
      if (this.mode === "trackpad" && now - this.#lastTap < 280) this.#held = true;
      else this.#timer = setTimeout(() => this.#hold(), HOLD_TIME);
      if (this.mode !== "trackpad") this.cursor = this.at(x, y);
      if (this.mode === "direct") {
        clearTimeout(this.#timer);
        this.#dragging = true;
        this.#button("down", 0);
      }
    }
    this.#fingers.set(id, { id, x, y, startX: x, startY: y });
    this.#most = Math.max(this.#most, this.#fingers.size);
    if (this.#fingers.size > 1) {
      clearTimeout(this.#timer);
      this.#endDrag();
      this.#held = false;
    }
  }

  #hold() {
    if (this.#moved || this.#fingers.size !== 1) return;
    this.#held = true;
    this.onHold();
  }

  #endDrag() {
    if (this.#dragging) this.#button("up", 0);
    this.#dragging = false;
  }

  move(id: number, x: number, y: number) {
    const f = this.#fingers.get(id);
    if (!f) return;
    const dx = x - f.x, dy = y - f.y;
    if (!this.#moved && Math.hypot(x - f.startX, y - f.startY) < TAP_MOVE) return;
    if (!this.#moved) {
      this.#moved = true;
      clearTimeout(this.#timer);
    }
    if (this.#fingers.size === 2) this.#pinch(f, x, y);
    else if (this.#fingers.size === 1 && this.#most === 1) this.#single(x, y, dx, dy);
    f.x = x;
    f.y = y;
  }

  #single(x: number, y: number, dx: number, dy: number) {
    if (this.mode === "direct") {
      this.cursor = this.at(x, y);
      if (this.#dragging) this.send({ k: "move", ...this.cursor });
      return;
    }
    const drag = this.#held;
    if (drag && !this.#dragging) {
      this.#dragging = true;
      this.#button("down", 0);
    }
    if (this.mode === "trackpad") {
      const l = layout(this.box, this.picture, this.view);
      const speed = 1 + Math.min(2, Math.hypot(dx, dy) / 12);
      const unit = (v: number) => Math.min(1, Math.max(0, v));
      this.cursor = { x: unit(this.cursor.x + (dx * speed) / l.width), y: unit(this.cursor.y + (dy * speed) / l.height) };
      this.send({ k: "move", ...this.cursor });
      this.#follow();
    } else if (drag) {
      this.cursor = this.at(x, y);
      this.send({ k: "move", ...this.cursor });
    } else {
      const want = { zoom: this.view.zoom, x: this.view.x + dx, y: this.view.y + dy };
      this.setView(want);
      this.#scroll(want.x - this.view.x, want.y - this.view.y);
    }
  }

  /** Keeps the remote pointer on screen while zoomed in. */
  #follow() {
    const l = layout(this.box, this.picture, this.view);
    const px = l.left + this.cursor.x * l.width, py = l.top + this.cursor.y * l.height, m = 48;
    const over = (p: number, size: number) => (p < m ? m - p : p > size - m ? size - m - p : 0);
    const ox = over(px, this.box.width), oy = over(py, this.box.height);
    if (this.view.zoom > 1 && (ox || oy)) this.setView({ ...this.view, x: this.view.x + ox, y: this.view.y + oy });
  }

  #scroll(dx: number, dy: number) {
    if (dx || dy) this.send({ k: "scroll", dx: -dx * 1.4, dy: -dy * 1.4 });
  }

  #pinch(f: Finger, x: number, y: number) {
    const other = [...this.#fingers.values()].find((o) => o.id !== f.id);
    if (!other) return;
    const before = Math.hypot(f.x - other.x, f.y - other.y), after = Math.hypot(x - other.x, y - other.y);
    if (before > 20 && Math.abs(after - before) > 0.5) this.zoomAt((x + other.x) / 2, (y + other.y) / 2, after / before);
    // The midpoint moves half as far as either finger.
    if (this.mode === "direct") this.setView({ ...this.view, x: this.view.x + (x - f.x) / 2, y: this.view.y + (y - f.y) / 2 });
    else this.#scroll((x - f.x) / 2, (y - f.y) / 2);
  }

  up(id: number, now = performance.now()) {
    if (!this.#fingers.delete(id) || this.#fingers.size) return;
    clearTimeout(this.#timer);
    const quick = now - this.#started < TAP_TIME;
    if (this.#dragging) this.#endDrag();
    else if (this.mode === "direct") return;
    else if (!this.#moved && this.#most === 2 && quick) this.#click(2);
    else if (!this.#moved && this.#most === 1) {
      const again = this.mode === "trackpad" && now - this.#lastTap < 600 && quick;
      if (this.#held && !again) this.#click(2);
      else {
        this.#click(0);
        this.#lastTap = now;
      }
    }
    this.#held = false;
  }

  cancel() {
    clearTimeout(this.#timer);
    this.#endDrag();
    this.#fingers.clear();
    this.#held = false;
  }
}
