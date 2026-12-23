/**
 * Phones draw their keyboard over the page. This keeps one measure of what is
 * left, as CSS lengths any screen can use:
 *   --visible   height of the part you can see
 *   --shift     how far the browser has pushed the page to show a field
 *   --keyboard  how much is covered at the bottom
 */
export const keyboard = $state({ up: false });

const v = globalThis.visualViewport;

function measure() {
  if (!v) return;
  const covered = Math.max(0, innerHeight - v.height * v.scale);
  const up = covered > 120;
  const css = document.documentElement.style;
  for (const [name, value] of [["visible", v.height], ["shift", v.offsetTop], ["keyboard", innerHeight - v.height - v.offsetTop]] as const) {
    if (up) css.setProperty("--" + name, `${Math.max(0, value)}px`);
    else css.removeProperty("--" + name);
  }
  const field = document.activeElement;
  if (up && !keyboard.up && field?.closest("dialog, form")) requestAnimationFrame(() => field.scrollIntoView({ block: "center" }));
  keyboard.up = up;
}

v?.addEventListener("resize", measure);
v?.addEventListener("scroll", measure);
