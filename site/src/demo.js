// The opening demo. One state, drawn twice: whatever happens on the phone has
// already happened on the computer, because they are the same screen.
const items = ["Bread", "Tomatoes", "Olive oil", "Birthday candles"];
const desktop = (touch) => `
  <div class="hill far"></div><div class="hill"></div>
  <div class="win photo" data-win="photo"><div class="title">Beach</div>
    <svg viewBox="0 0 90 56"><path fill="#f7dfae" d="M0 0h90v56H0z"/><circle cx="66" cy="15" r="7" fill="#fff6dc"/><path fill="#3c8aa8" d="M0 24h90v14H0z"/><path fill="#e9c58b" d="M0 38c20-5 40 4 90-2v20H0z"/><path fill="#c8420a" d="M20 44l10-20 10 20z"/><path fill="#fff" d="M30 24l3 20h-6z"/></svg></div>
  <div class="win list" data-win="list"><div class="title">Shopping</div>${items.map((t, i) => `<button ${touch ? "" : 'tabindex="-1"'} data-item="${i}" aria-pressed="false"><i></i><span>${t}</span></button>`).join("")}</div>
  <svg class="pointer" viewBox="0 0 24 24"><path d="M4 2l15 12-7 1-4 7z" fill="#17191b" stroke="#fff" stroke-width="1.6"/></svg>${touch ? '<div class="finger"></div>' : ""}`;

export function start() {
  const big = document.querySelector("[data-computer]"), small = document.querySelector("[data-phone]");
  big.innerHTML = desktop(false);
  small.innerHTML = desktop(true);
  const both = [big, small], finger = small.querySelector(".finger");
  const state = { done: [true, false, false, false], at: { list: [0, 0], photo: [0, 0] }, pointer: [62, 50], top: "list" };

  // Positions are in hundredths of the screen's width, so both sizes agree.
  function draw() {
    for (const s of both) {
      state.done.forEach((d, i) => s.querySelector(`[data-item="${i}"]`).setAttribute("aria-pressed", d));
      for (const [name, [x, y]] of Object.entries(state.at)) {
        const w = s.querySelector(`[data-win="${name}"]`);
        w.style.transform = `translate(${x}cqw, ${y}cqw)`;
        w.style.zIndex = name === state.top ? 2 : 1;
      }
      s.querySelector(".pointer").style.transform = `translate(${state.pointer[0]}cqw, ${state.pointer[1]}cqw)`;
    }
  }
  const spot = (e) => {
    const r = small.getBoundingClientRect();
    return [((e.clientX - r.left) / r.width) * 100, ((e.clientY - r.top) / r.width) * 100];
  };
  const press = (on, [x, y] = state.pointer) => { finger.classList.toggle("on", on); finger.style.transform = `translate(${x}cqw, ${y}cqw)`; };

  let drag, playing = true, moved = false;
  small.addEventListener("pointerdown", (e) => {
    playing = false;
    const win = e.target.closest("[data-win]"), p = spot(e);
    state.pointer = p;
    moved = false;
    press(true, p);
    if (win) { state.top = win.dataset.win; drag = { name: win.dataset.win, from: p, start: [...state.at[win.dataset.win]] }; }
    draw();
  });
  addEventListener("pointermove", (e) => {
    if (!drag) return;
    const p = spot(e), dx = p[0] - drag.from[0], dy = p[1] - drag.from[1];
    if (Math.hypot(dx, dy) > 1.5) moved = true;
    if (!moved) return;
    const [w, h, left, top] = drag.name === "list" ? [37, 29, 8, 8] : [36, 27, 52, 17];
    const keep = (v, lo, hi) => Math.min(hi, Math.max(lo, v));
    state.pointer = p;
    state.at[drag.name] = [keep(drag.start[0] + dx, -left, 100 - left - w), keep(drag.start[1] + dy, -top, 62.5 - top - h)];
    press(true, p);
    draw();
  });
  const release = () => { drag = undefined; press(false); };
  addEventListener("pointerup", release);
  addEventListener("pointercancel", release);
  small.addEventListener("click", (e) => {
    const item = e.target.closest("[data-item]");
    if (!item || moved) return;
    playing = false;
    state.done[item.dataset.item] = !state.done[item.dataset.item];
    draw();
  });
  draw();

  // One short performance on arrival, then it is the visitor's turn.
  if (matchMedia("(prefers-reduced-motion: reduce)").matches) return;
  const glide = (to, ms, each = () => {}) => new Promise((done) => {
    const from = [...state.pointer], t0 = performance.now();
    const step = (t) => {
      if (!playing) return done();
      const k = Math.min(1, (t - t0) / ms), e = k < 0.5 ? 4 * k ** 3 : 1 - (-2 * k + 2) ** 3 / 2;
      state.pointer = [from[0] + (to[0] - from[0]) * e, from[1] + (to[1] - from[1]) * e];
      each(state.pointer);
      draw();
      k < 1 ? requestAnimationFrame(step) : done();
    };
    requestAnimationFrame(step);
  });
  const wait = (ms) => new Promise((r) => setTimeout(r, ms));
  (async () => {
    await wait(900);
    await glide([14, 21.5], 700);
    if (!playing) return;
    press(true); await wait(140);
    if (!playing) return;
    state.done[1] = true; draw(); await wait(160); press(false);
    await wait(350);
    await glide([70, 19], 650);
    if (!playing) return;
    state.top = "photo"; press(true); await wait(250);
    const from = [...state.pointer];
    await glide([62, 31], 900, (p) => { state.at.photo = [p[0] - from[0], p[1] - from[1]]; press(true); });
    if (playing) press(false);
  })();
}
