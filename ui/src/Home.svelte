<script lang="ts">
  import Icon from "./Icon.svelte";
  import Sheet from "./Sheet.svelte";
  import { listDevices } from "./lib/api";
  import { forget } from "./lib/connection.svelte";
  import { inApp, parseCode, scan } from "./lib/native";
  import { paired } from "./lib/paired.svelte";
  import type { Listed, Paired } from "./lib/types";

  let { onopen, onpair }: { onopen: (id: string) => void; onpair: (addr: string, code?: string) => void } = $props();

  let listed = $state<Listed[]>();
  let looking = $state(true);
  let adding = $state(false);
  let typed = $state("");
  let editing = $state(false);

  async function look() {
    looking = true;
    // Any computer you are paired with can describe the rest; first answer wins.
    listed = await Promise.any(paired.list.map(listDevices)).catch(() => listed);
    for (const d of listed ?? []) if (d.id && paired.get(d.id)) paired.change(d.id, { addr: d.addr, name: d.name });
    looking = false;
  }
  $effect(() => { look(); });

  let unread = $state(false);
  async function scanCode() {
    const text = await scan();
    if (!text) return;
    const found = parseCode(text);
    unread = !found;
    if (found) onpair(found.addr, found.code);
  }

  const status = (p: Paired) => {
    if (!listed) return looking ? "" : "Can’t tell if it’s awake";
    const found = listed.find((d) => d.id === p.id);
    // The computer that answered doesn't list itself.
    if (!found) return listed.some((d) => d.addr === p.addr && !d.online) ? "Asleep or switched off" : "Ready";
    return "Ready";
  };
  const unpaired = $derived((listed ?? []).filter((d) => d.tandem && d.id && !paired.get(d.id)));
  const without = $derived((listed ?? []).filter((d) => d.online && !d.tandem));
  const system: Record<string, string> = { macos: "Mac", macOS: "Mac", windows: "Windows", linux: "Linux", android: "Android", iOS: "iPhone or iPad" };
</script>

<svelte:document onvisibilitychange={() => !document.hidden && look()} />

<main class="page">
  <header>
    <h1>Your devices</h1>
    {#if looking && !listed}<span class="spin soft" role="status" aria-label="Checking your devices"></span>{/if}
  </header>

  {#if paired.list.length}
    <ul>
      {#each paired.list as p (p.id)}
        <li>
          <button class="device" onclick={() => onopen(p.id)}>
            <span class="glyph"><Icon name={p.os === "android" ? "phone" : "computer"} size={26} /></span>
            <span class="text"><b>{p.name}</b><span class="soft">{status(p) || system[p.os] || p.os}</span></span>
            <Icon name="next" size={20} />
          </button>
          {#if editing}<button class="link" onclick={() => { forget(p.id); paired.remove(p.id); }}>Remove {p.name}</button>{/if}
        </li>
      {/each}
    </ul>
  {:else}
    <p class="soft">Open Tandem on the computer you want to use, choose <b>Add a device</b>, and point this device’s camera at the square code.</p>
  {/if}

  {#if unpaired.length}
    <section>
      <h2>Also has Tandem</h2>
      <ul>
        {#each unpaired as d (d.id)}
          <li>
            <button class="device" onclick={() => onpair(d.addr)}>
              <span class="glyph"><Icon name="plus" size={26} /></span>
              <span class="text"><b>{d.name}</b><span class="soft">{system[d.os] ?? d.os}. Tap to connect</span></span>
            </button>
          </li>
        {/each}
      </ul>
    </section>
  {/if}

  <footer>
    <button class={["button", { quiet: paired.list.length > 0 }]} onclick={() => (inApp ? scanCode() : (adding = true))}>{inApp ? "Scan a code" : "Add a device"}</button>
    {#if paired.list.length}<button class="link" onclick={() => (editing = !editing)}>{editing ? "Done" : "Edit list"}</button>{/if}
  </footer>
  {#if inApp}<button class="link" onclick={() => (adding = true)}>Add without scanning</button>{/if}
  {#if unread}<p class="bad" role="alert">That code isn’t from Tandem. Look for the one under “Add a device” on your computer.</p>{/if}
</main>

{#if adding}
  <Sheet title="Add a device" onclose={() => (adding = false)}>
    <p>On the other computer, open Tandem and choose <b>Add a device</b>. Then point this device’s camera at the square code.</p>
    <form onsubmit={(e) => { e.preventDefault(); adding = false; onpair(typed.trim().replace(/^https?:\/\//, "").replace(/[/#].*$/, "").replace(/:\d+$/, "")); }}>
      <label for="addr" class="soft">No camera? Type the computer’s Tailscale name.</label>
      <input id="addr" class="field" bind:value={typed} autocapitalize="none" autocorrect="off" spellcheck="false" enterkeyhint="go" placeholder="kitchen-pc" />
      <button class="button wide" disabled={!typed.trim()}>Find it</button>
    </form>
    {#if without.length}
      <p class="soft">{without.map((d) => d.name).join(", ")} {without.length === 1 ? "is" : "are"} on Tailscale but {without.length === 1 ? "doesn’t" : "don’t"} have Tandem running.</p>
    {/if}
  </Sheet>
{/if}

<style>
  main { display: grid; gap: 1.6rem; }
  header { display: flex; align-items: center; justify-content: space-between; padding-top: 0.5rem; }
  ul { list-style: none; margin: 0; padding: 0; display: grid; gap: 0.6rem; }
  section { display: grid; gap: 0.7rem; }
  .device {
    width: 100%; display: flex; align-items: center; gap: 1rem; padding: 1.05rem 1.1rem; text-align: left;
    background: var(--surface); border-radius: var(--radius); transition: transform 120ms var(--ease);
  }
  .device:active { transform: scale(0.985); background: var(--sunken); }
  .glyph { display: grid; place-items: center; width: 48px; height: 48px; border-radius: 13px; background: var(--sunken); flex: none; }
  .text { flex: 1; min-width: 0; display: grid; }
  .text b { font-weight: 630; overflow-wrap: anywhere; }
  .text .soft { font-size: 0.92rem; }
  footer { display: flex; justify-content: space-between; align-items: center; }
  form { display: grid; gap: 0.7rem; }
</style>
