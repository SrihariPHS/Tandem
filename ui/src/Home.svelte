<script lang="ts">
  import Updates from "./Updates.svelte";
  import Icon from "./Icon.svelte";
  import Sheet from "./Sheet.svelte";
  import { listDevices, pair } from "./lib/api";
  import { forget } from "./lib/connection.svelte";
  import { canShare, inApp, parseCode, scan } from "./lib/native";
  import { paired } from "./lib/paired.svelte";
  import { rows, type Row } from "./lib/devices";
  import type { Listed } from "./lib/types";

  let { onopen, onpair, onshare, local, settings = false }: { settings?: boolean; /** A key for this computer’s own Tandem, when it can be asked. */ local?: string; onshare: () => void; onopen: (id: string) => void; onpair: (addr: string, code?: string) => void } = $props();

  let listed = $state<Listed[]>();
  let pending = false;
  let looking = $state(true);
  /** The steps for adding a computer, also shown when there are none yet. */
  let guide = $state(false);
  let adding = $state(false);
  let typed = $state("");
  let editing = $state(false);

  async function look() {
    if (pending) return;
    pending = true;
    looking = true;
    // Any computer you are paired with can describe the rest; first answer wins.
    const from = local ? [{ addr: "127.0.0.1", token: local }] : paired.list;
    listed = await Promise.any(from.map(listDevices)).catch(() => listed);
    for (const d of listed ?? []) if (d.id && paired.get(d.id)) paired.change(d.id, { addr: d.addr, name: d.name });
    pending = false;
    looking = false;
    if (!local) join();
  }

  let opening = $state("");
  let disposed = false;
  $effect(() => () => { disposed = true; });

  async function connect(r: Row) {
    if (r.paired && r.id) return onopen(r.id);
    if (!local || !r.linked) return onpair(r.addr);
    opening = r.addr;
    const device = await pair(r.addr, undefined, AbortSignal.timeout(10000), true).catch(() => undefined);
    if (disposed) return;
    opening = "";
    if (!device) return onpair(r.addr);
    paired.put(device);
    onopen(device.id);
  }

  /** Linked devices already allow this one, so nobody is asked anything. */
  const joined = new Set<string>();
  async function join() {
    for (const d of listed ?? []) {
      if (d.current || !d.linked || !d.tandem || !d.id || (local && d.here) || paired.get(d.id) || joined.has(d.id)) continue;
      joined.add(d.id);
      const p = await pair(d.addr, undefined, AbortSignal.timeout(10_000), true).catch(() => undefined);
      if (p) paired.add(p);
    }
  }
  $effect(() => {
    look();
    // Online and offline stay true while this page is being looked at, and cost nothing otherwise.
    const again = setInterval(() => document.hidden || look(), local ? 6000 : 10_000);
    return () => clearInterval(again);
  });

  let unread = $state(false);
  async function scanCode() {
    const text = await scan();
    if (!text) return;
    const found = parseCode(text);
    unread = !found;
    if (found) onpair(found.addr, found.code);
  }

  const current = $derived(listed?.find(d => d.current || (local && d.here)));
  const mine = $derived(rows(paired.list, listed, looking, !!local));
  const unpaired = $derived((listed ?? []).filter((d) => d.tandem && d.id && !d.here && !d.current && !d.linked && !paired.get(d.id)));
  const without = $derived((listed ?? []).filter((d) => !d.current && d.online && !d.tandem && !d.linked));
  const system: Record<string, string> = { macos: "Mac", macOS: "Mac", windows: "Windows", linux: "Linux", android: "Android", iOS: "iPhone or iPad" };
</script>

{#snippet selfRow()}
  {#if current || canShare || settings}
    <button class="device self" disabled={!settings && !canShare} onclick={onshare}>
      <span class="glyph"><Icon name={canShare || current?.os === "iOS" || current?.os === "android" ? "phone" : "computer"} size={24} /></span>
      <span class="text"><b>{current?.name || (canShare ? "This phone" : "This computer")}</b>
        <span class="soft state">{#if current?.online}<i class="online" aria-hidden="true"></i>{/if}This device{current?.online ? " · Online" : ""}</span>
      </span>
      {#if settings || canShare}<span class="action">{settings ? "Settings" : "Sharing"}</span>{/if}
    </button>
  {/if}
{/snippet}

{#snippet nearby()}
  <section>
    <h2>{mine.length ? "Also has Tandem" : "Ready to connect"}</h2>
    <ul>
      {#each unpaired as d (d.id)}
        <li>
          <button class="device" onclick={() => onpair(d.addr)}>
            <span class="glyph"><Icon name="plus" size={26} /></span>
            <span class="text"><b>{d.name}</b><span class="soft">{system[d.os] ?? d.os}. {local ? "Choose" : "Tap"} to connect</span></span>
          </button>
        </li>
      {/each}
    </ul>
  </section>
{/snippet}

<svelte:document onvisibilitychange={() => !document.hidden && look()} />

{#if local && looking && !listed && !mine.length && !guide}
<main class="page"><p class="soft seek" role="status"><span class="spin"></span>Checking your devices…</p></main>
{:else if local && (guide || (!mine.length && !unpaired.length))}
<main class="page">
  {#if guide}<button class="link back" onclick={() => (guide = false)}>Back to your devices</button>{/if}
  <h1>{mine.length ? "Add another device" : "Use your other devices from here"}</h1>
  {#if !guide}{@render selfRow()}{/if}
  <ol>
    <li>Open Tandem on the other device. On an Android phone, also choose to share its screen.</li>
    <li>It appears here by itself. Choose it.</li>
    <li>Say yes on the other device, just this once.</li>
  </ol>
  {#if unpaired.length}{@render nearby()}{:else}<p class="soft seek" role="status"><span class="spin"></span>Looking for devices with Tandem open</p>{/if}
  {#if without.length}<p class="soft">{without.map((d) => d.name).join(", ")} {without.length === 1 ? "is" : "are"} on Tailscale, but Tandem isn’t open there.</p>{/if}
  <p class="soft">An iPhone or iPad can use this computer, but Apple doesn’t let any app control one.</p>
  <button class="button quiet" onclick={() => (adding = true)}>Type its name instead</button>
</main>
{:else if guide || (!mine.length && !unpaired.length)}
<main class="page first">
  {#if guide}<button class="link back" onclick={() => (guide = false)}>Back to your devices</button>{/if}
  <svg class="scene" viewBox="0 0 320 210" aria-hidden="true">
    <rect x="28" y="22" width="212" height="140" rx="14" fill="#17191b" /><rect x="37" y="31" width="194" height="122" rx="7" fill="#fff" />
    <path d="M112 162h44l7 24h-58z" fill="#17191b" /><rect x="86" y="182" width="96" height="9" rx="4.5" fill="#17191b" />
    <g class="code" fill="#17191b" transform="translate(95 53)">
      <path fill-rule="evenodd" d="M0 0h26v26H0zM5 5v16h16V5zM52 0h26v26H52zM57 5v16h16V5zM0 52h26v26H0zM5 57v16h16V57zM9.5 9.5h7v7h-7zM61.5 9.5h7v7h-7zM9.5 61.5h7v7h-7z" />
      <path d="M32 0h7v7h-7zM39 12h7v8h-7zM32 24h7v8h-7zM0 32h8v7H0zM14 35h12v7H14zM37 37h8v8h-8zM52 32h7v8h-7zM66 36h12v7H66zM32 52h7v14h-7zM45 52h8v7h-8zM59 50h7v9h-7zM71 52h7v7h-7zM45 66h14v7H45zM66 65h12v13H66zM32 73h7v5h-7z" />
    </g>
    <g class="held">
      <rect x="188" y="56" width="88" height="146" rx="17" fill="#17191b" stroke="#ffd447" stroke-width="7" paint-order="stroke" /><rect x="194" y="62" width="76" height="134" rx="12" fill="#fff" />
      <g fill="#17191b" transform="translate(209 104) scale(.59)">
        <path fill-rule="evenodd" d="M0 0h26v26H0zM5 5v16h16V5zM52 0h26v26H52zM57 5v16h16V5zM0 52h26v26H0zM5 57v16h16V57zM9.5 9.5h7v7h-7zM61.5 9.5h7v7h-7zM9.5 61.5h7v7h-7z" />
        <path d="M32 0h7v7h-7zM39 12h7v8h-7zM32 24h7v8h-7zM0 32h8v7H0zM14 35h12v7H14zM37 37h8v8h-8zM52 32h7v8h-7zM66 36h12v7H66zM32 52h7v14h-7zM45 52h8v7h-8zM59 50h7v9h-7zM71 52h7v7h-7zM45 66h14v7H45zM66 65h12v13H66zM32 73h7v5h-7z" />
      </g>
      <path d="M202 112V97h15M247 97h15v15M262 142v15h-15M217 157h-15v-15" fill="none" stroke="#1c7a50" stroke-width="4.5" stroke-linecap="round" stroke-linejoin="round" />
    </g>
  </svg>
  <h1>{mine.length ? "Add another computer" : "Add your computer"}</h1>
  <ol>
    <li>Go to the computer and open Tandem.</li>
    <li>Choose <b>Add a device</b>. A square code appears.</li>
    <li>{inApp ? "Tap the button below" : "Open this device’s camera"} and point it at the code.</li>
  </ol>
  <div class="do">
    {#if unread}<p class="bad" role="alert">That code isn’t from Tandem. Look for the one under “Add a device” on your computer.</p>{/if}
    {#if inApp}<button class="button wide" onclick={scanCode}>Scan the code</button>{/if}
    <button class={inApp ? "link" : "button quiet wide"} onclick={() => (adding = true)}>Type the computer’s name instead</button>
    {#if canShare && !guide}<button class="link" onclick={onshare}>Or share this phone’s screen</button>{/if}
  </div>
  {#if canShare}<Updates />{/if}
</main>
{:else}
<main class={["page", { desktop: !!local }]}>
  <header>
    <h1>Your devices</h1>
    {#if local}<button class="link" disabled={looking} onclick={look}>{looking ? "Checking…" : "Refresh"}</button>
    {:else if looking && !listed}<span class="spin soft" role="status" aria-label="Checking your devices"></span>{/if}
  </header>

  {@render selfRow()}
  {#if mine.length}
    <ul>
      {#each mine as r (r.key)}
        <li>
          <button class="device" disabled={!!opening || (!r.paired && r.state !== "online") || (!!local && (r.state === "offline" || r.state === "waiting"))} onclick={() => connect(r)}>
            <span class="glyph"><Icon name={r.os === "android" || r.os === "iOS" ? "phone" : "computer"} size={26} /></span>
            <span class="text"><b>{r.name}</b><span class="soft state"><i class={r.state} aria-hidden="true"></i>{r.note}</span></span>
            {#if local}
              {#if r.state === "online" || (r.paired && r.state === "unknown")}<span class="connect">{opening === r.addr ? "Opening…" : "Connect"}</span>{/if}
            {:else if r.paired}<Icon name="next" size={20} />{/if}
          </button>
          {#if editing && r.linked}<p class="soft linked">Linked. To remove it, open Tandem on one of your computers and look under Linked devices.</p>
          {:else if editing && r.id}<button class="link" onclick={() => { forget(r.id!); paired.remove(r.id!); }}>Remove {r.name}</button>{/if}
        </li>
      {/each}
    </ul>
  {/if}

  {#if unpaired.length}{@render nearby()}{/if}

  <footer>
    <button class="button quiet" onclick={() => (guide = true)}>Add a device</button>
    {#if mine.some(r => !r.linked)}<button class="link" onclick={() => (editing = !editing)}>{editing ? "Done" : "Edit list"}</button>{/if}
  </footer>
  {#if canShare}<Updates />{/if}
</main>
{/if}

{#if adding}
  <Sheet title="Type its name" onclose={() => (adding = false)}>
    <form onsubmit={(e) => { e.preventDefault(); adding = false; onpair(typed.trim().replace(/^https?:\/\//, "").replace(/[/#].*$/, "").replace(/:\d+$/, "")); }}>
      <label for="addr" class="soft">Use the address shown under the square code, or the computer’s name in Tailscale.</label>
      <!-- svelte-ignore a11y_autofocus -->
      <input id="addr" autofocus class="field" bind:value={typed} autocapitalize="none" autocorrect="off" spellcheck="false" enterkeyhint="go" placeholder="kitchen-pc" />
      <button class="button wide" disabled={!typed.trim()}>Find it</button>
    </form>
    {#if without.length}
      <p class="soft">{without.map((d) => d.name).join(", ")} {without.length === 1 ? "is" : "are"} on Tailscale but {without.length === 1 ? "doesn’t" : "don’t"} have Tandem running.</p>
    {/if}
  </Sheet>
{/if}

<style>
  .desktop { gap: 1rem; }
  .desktop h1 { font-size: 1.55rem; }
  .desktop .device { padding: 0.9rem; gap: 0.75rem; border: 1px solid var(--line); border-radius: 14px; }
  .desktop .device:enabled:hover { border-color: var(--soft); }
  .desktop .device:disabled { cursor: default; }
  .desktop .device:disabled .glyph { color: var(--soft); }
  .desktop .glyph { width: 40px; height: 40px; border-radius: 10px; }
  .connect { background: var(--ink); color: var(--ground); font-weight: 600; font-size: 0.9rem; border-radius: 10px; padding: 0.5rem 0.85rem; }

  main { display: grid; gap: 1.6rem; justify-items: stretch; }
  .back { align-self: start; }
  .first { min-height: 100dvh; display: flex; flex-direction: column; align-items: stretch; gap: 1.4rem; padding-top: calc(var(--safe-top) + 1rem); }
  .scene { width: 100%; max-height: 34dvh; background: #ffd447; border-radius: 26px; padding: 0.6rem; }
  .held { animation: arrive 900ms var(--ease) both; }
  @keyframes arrive { from { transform: translate(46px, 30px); } }
  ol { margin: 0; padding: 0; list-style: none; counter-reset: step; display: grid; gap: 0.95rem; align-content: start; font-size: 1.1rem; }
  ol li::before { content: counter(step); font-weight: 700; width: 2rem; height: 2rem; display: grid; place-items: center; border-radius: 50%; background: var(--sunken); position: absolute; left: 0; top: 0; }
  ol li { counter-increment: step; position: relative; padding-left: 2.8rem; min-height: 2rem; padding-top: 0.15rem; }
  .do { display: grid; gap: 0.4rem; justify-items: center; margin-top: auto; }
  @media (min-width: 700px) { .first { min-height: 0; padding-top: 8dvh; } .do { justify-items: start; } }
  @media (max-height: 480px) { .scene { display: none; } }
  @media (prefers-reduced-motion: reduce) { .held { animation: none; } }
  header { display: flex; align-items: center; justify-content: space-between; padding-top: 0.5rem; }
  ul { list-style: none; margin: 0; padding: 0; display: grid; gap: 0.6rem; }
  section { display: grid; gap: 0.7rem; }
  .device {
    width: 100%; display: flex; align-items: center; gap: 1rem; padding: 1.05rem 1.1rem; text-align: left;
    background: var(--surface); border-radius: var(--radius); transition: transform 120ms var(--ease);
  }
  .device.self { background: transparent; border-color: var(--line); border-width: 1px; border-style: solid; }
  .self:disabled { cursor: default; }
  .action { font-size: 0.9rem; font-weight: 600; }
  .device:active { transform: scale(0.985); background: var(--sunken); }
  .glyph { display: grid; place-items: center; width: 48px; height: 48px; border-radius: 13px; background: var(--sunken); flex: none; }
  .text { flex: 1; min-width: 0; display: grid; }
  .text b { font-weight: 630; overflow-wrap: anywhere; }
  .text .soft { font-size: 0.92rem; }
  .state { display: flex; align-items: baseline; gap: 0.5rem; }
  .state i { flex: none; width: 9px; height: 9px; border-radius: 50%; border: 2px solid currentColor; }
  .state .online { background: var(--on); border-color: var(--on); }
  .state .waiting { border-color: var(--on); }
  .state .unknown { border-style: dotted; }
  .linked { padding: 0.4rem 1.1rem 0; font-size: 0.92rem; }
  footer { display: flex; justify-content: space-between; align-items: center; }
  form { display: grid; gap: 0.7rem; }
  .seek { display: flex; align-items: center; gap: 0.7rem; }
  .button.quiet { justify-self: start; }
</style>
