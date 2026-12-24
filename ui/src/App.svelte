<script lang="ts">
  import Computer from "./Computer.svelte";
  import Desktop from "./Desktop.svelte";
  import Home from "./Home.svelte";
  import Pair from "./Pair.svelte";
  import Viewer from "./Viewer.svelte";
  import { bars, share } from "./lib/native";
  import { paired } from "./lib/paired.svelte";

  bars(false);
  // A phone that turns dark in the evening changes its icons too.
  matchMedia("(prefers-color-scheme: dark)").addEventListener("change", () => screen.at !== "view" && bars(false));

  // Secrets arrive after "#", which browsers never send, and leave the address bar at once.
  const hash = new URLSearchParams(location.hash.slice(1));
  const admin = hash.get("local") ?? sessionStorage.getItem("tandem.local");
  const code = hash.get("pair") ?? undefined;
  /** The desktop app opens one window for each device being used. */
  const only = hash.get("view");
  if (location.hash) history.replaceState(null, "", location.pathname);
  if (admin) sessionStorage.setItem("tandem.local", admin);

  const served = location.protocol === "http:";
  type Screen = { at: "home" } | { at: "pair"; addr: string; code?: string } | { at: "view"; id: string } | { at: "share"; token: string };
  // A computer's own address opens straight onto that computer the first time.
  const start: Screen = only && paired.get(only) ? { at: "view", id: only } : hash.has("devices") ? { at: "home" } : served && (code || !paired.list.length) ? { at: "pair", addr: location.hostname, ...(code ? { code } : {}) } : { at: "home" };
  let screen = $state<Screen>(start);
  /** A new object each time, so opening the same computer again starts afresh. */
  const view = (id: string) => (screen = { at: "view", id });

  async function shareThis() {
    const token = await share();
    if (token) go({ at: "share", token });
  }

  // The phone's back gesture walks back through Tandem rather than leaving it.
  function go(next: Screen) {
    if (next.at !== "home") history.pushState(null, "");
    screen = next;
  }
</script>

<svelte:window onpopstate={() => (screen = { at: "home" })} />

{#if admin}
  <Desktop token={admin} />
{:else if screen.at === "share"}
  <Computer token={screen.token} onback={() => history.back()} />
{:else if screen.at === "pair"}
  <Pair addr={screen.addr} code={screen.code} onpaired={view} onback={paired.list.length ? () => (screen = { at: "home" }) : undefined} />
{:else if screen.at === "view"}
  {#key screen}
    <Viewer id={screen.id} onswitch={view} onhome={() => (screen = { at: "home" })} />
  {/key}
{:else}
  <Home onshare={shareThis} onopen={(id) => go({ at: "view", id })} onpair={(addr, code) => go({ at: "pair", addr, ...(code ? { code } : {}) })} />
{/if}
