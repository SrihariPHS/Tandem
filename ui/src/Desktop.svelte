<script lang="ts">
  import Computer from "./Computer.svelte";
  import Home from "./Home.svelte";
  import Pair from "./Pair.svelte";
  import { canView, openBrowser, openWindow } from "./lib/desktop";
  import { paired } from "./lib/paired.svelte";

  let { token }: { token: string } = $props();

  let side = $state<"here" | "there">("here");
  let chosen = false;
  let pairing = $state<{ addr: string; code?: string }>();
  let watched = $state(false);

  function view(id: string) {
    pairing = undefined;
    openWindow(id, paired.get(id)?.os ?? "");
  }
</script>

<div class="bar">
  <div class="sides" role="group" aria-label="What to show">
    <button aria-pressed={side === "there"} onclick={() => { chosen = true; side = "there"; pairing = undefined; }}>Other devices</button>
    <button aria-pressed={side === "here"} onclick={() => { chosen = true; side = "here"; }}>{#if watched}<i class="dot"></i>Sharing screen{:else}This computer{/if}</button>
  </div>
</div>

<!-- Kept running while hidden: a device asking to join must always be seen. -->
<div hidden={side !== "here"}>
  <Computer {token} onlinked={() => { if (!chosen) side = "there"; }} onasked={() => { chosen = true; side = "here"; }} onwatched={(on) => (watched = on)} />
</div>
{#if side === "there"}
  {#if !canView}
    <main class="page browser">
      <h1>Use your other devices from here</h1>
      <p class="soft">On Linux this opens in your web browser. Bookmark the page to come back to it.</p>
      <button class="button wide" onclick={openBrowser}>Open in the browser</button>
    </main>
  {:else if pairing}
    <Pair {token} addr={pairing.addr} code={pairing.code} onpaired={view} onback={() => (pairing = undefined)} />
  {:else}
    <Home local={token} onshare={() => { chosen = true; side = "here"; }} settings onopen={view} onpair={(addr, code) => (pairing = { addr, ...(code ? { code } : {}) })} />
  {/if}
{/if}

<style>
  .bar { position: sticky; top: 0; z-index: 1; background: var(--ground); padding: 0.9rem 1.25rem 0.4rem; }
  .sides { max-width: 31.5rem; margin: 0 auto; display: grid; grid-template-columns: 1fr 1fr; gap: 4px; padding: 4px; border-radius: 15px; background: var(--sunken); }
  .sides button { min-height: 44px; border-radius: 11px; font-weight: 600; color: var(--soft); display: inline-flex; align-items: center; justify-content: center; gap: 0.5rem; transition: background 160ms, color 160ms; }
  .sides button:hover { color: var(--ink); }
  .sides [aria-pressed="true"] { background: light-dark(#fff, #434a50); color: var(--ink); box-shadow: 0 1px 2px rgb(0 0 0 / 0.12); }
  .dot { width: 9px; height: 9px; border-radius: 50%; background: var(--live); }
  .browser { display: grid; gap: 1.1rem; }
</style>
