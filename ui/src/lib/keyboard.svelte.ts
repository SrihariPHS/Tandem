/**
 * Phones draw their keyboard over the page. This keeps one measure of what is
 * left, as CSS lengths any screen can use:
 *   --visible   height of the part you can see
 *   --shift     how far the browser has pushed the page to show a field
 *   --keyboard  how much is covered at the bottom
 * The Android app also says how much its system bars cover (--inset-…), which
 * its page cannot find out alone.
 */
export const keyboard = $state({ up: false });

/** The keyboard's height as told by the Android app, whose page is never resized. */
let told: number | undefined;
const v = globalThis.visualViewport;

function measure() {
  if (!v) return;
  const covered = told ?? Math.max(0, innerHeight - v.height * v.scale);
  const height = told === undefined ? v.height : innerHeight - told;
  const up = covered > 120;
  const css = document.documentElement.style;
  for (const [name, value] of [["visible", height], ["shift", v.offsetTop], ["keyboard", innerHeight - height - v.offsetTop]] as const) {
    if (up) css.setProperty("--" + name, `${Math.max(0, value)}px`);
    else css.removeProperty("--" + name);
  }
  const field = document.activeElement;
  if (up && !keyboard.up && field?.closest("dialog, form")) requestAnimationFrame(() => field.scrollIntoView({ block: "center" }));
  keyboard.up = up;
}

v?.addEventListener("resize", measure);
v?.addEventListener("scroll", measure);
addEventListener("tandem-insets", (e) => {
  const { top, bottom, keyboard: height } = (e as CustomEvent<{ top: number; bottom: number; keyboard: number }>).detail;
  const css = document.documentElement.style;
  css.setProperty("--inset-top", `${top}px`);
  css.setProperty("--inset-bottom", `${height ? 0 : bottom}px`);
  told = height;
  measure();
});
