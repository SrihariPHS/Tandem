/** Whether this device is mainly used with a mouse or trackpad. It can change: tablets gain and lose keyboards. */
const mouse = matchMedia("(hover: hover) and (pointer: fine)");
export const pointer = $state({ mouse: mouse.matches });
mouse.addEventListener("change", () => (pointer.mouse = mouse.matches));
