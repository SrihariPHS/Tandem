/**
 * What the desktop app adds to the page. It has no scripting bridge: the window
 * holds the settings key, so the app only watches for these three addresses.
 */
const ask = (path: string) => location.assign(`${location.origin}/${path}`);

/** Each device gets a window of its own, beside this computer's settings. */
export const openWindow = (id: string, os: string) => ask(`window#${new URLSearchParams({ view: id, os })}`);
export const openBrowser = () => ask("browser");

/** The web view on Linux is built without video calling, which the picture needs. */
export const canView = typeof RTCPeerConnection !== "undefined";
