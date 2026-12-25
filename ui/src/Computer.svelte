<script lang="ts">
  import Updates from "./Updates.svelte";
  import { appInfo } from "./lib/native";
  import { untrack } from "svelte";
  import { call } from "./lib/api";
  import type { Permissions } from "./lib/types";

  let { token, onback, onlinked, onasked, onwatched }: { token: string; onback?: () => void; onlinked?: () => void; onasked?: () => void; onwatched?: (on: boolean) => void } = $props();

  interface Device { id: string; name: string; permissions: Permissions; lastSeen: number; linked: boolean }
  interface State {
    version: number; openAtLogin: boolean | null; name: string; os: string; enabled: boolean; tailscale: "ok" | "checking" | "notInstalled" | "signedOut" | "stopped"; address?: string;
    screenAllowed: boolean; inputAllowed: boolean; requests: { id: string; name: string }[];
    code?: { digits: string; url: string; qr: string; expires: number; link: boolean };
    links: { addr: string; name: string }[];
    sessions: { id: string; grant: string; name: string; viewing: boolean }[]; devices: Device[];
  }

  let now = $state<State>();
  let lost = $state(false);
  let commands = $state(false);
  let link = $state(true);
  /** The linked device they are about to unlink. */
  let parting = $state("");
  let skipped = $state(false);
  /** They have been to the setting and it is still off. */
  let tried = $state(false);
  let open = $state("");
  const LOCAL = "127.0.0.1";

  // Each answer arrives when something changes, so nothing polls while idle.
  $effect(() => {
    const stop = new AbortController();
    // Untracked: this loop writes `now`, and must not restart itself by reading it.
    untrack(async () => {
      while (!stop.signal.aborted) {
        try {
          const initial = !now;
          now = await call<State>(LOCAL, `/api/admin/state?since=${now?.version ?? 0}`, { token, signal: stop.signal });
          if (initial && (now.links.length || now.devices.length) && !now.requests.length && !now.sessions.some(s => s.viewing)) onlinked?.();
          lost = false;
        } catch {
          if (stop.signal.aborted) return;
          lost = true;
          await new Promise((r) => setTimeout(r, 2000));
        }
      }
    });
    return () => stop.abort();
  });
  const act = (body: object) => call(LOCAL, "/api/admin/do", { token, body }).catch(() => (lost = true));
  const permit = (d: Device, part: Partial<Permissions>) =>
    call(LOCAL, `/api/admin/devices/${d.id}/permissions`, { method: "PATCH", token, body: { ...d.permissions, ...part } }).catch(() => (lost = true));

  const viewing = $derived(now?.sessions.filter((s) => s.viewing) ?? []);
  const asking = $derived(!!now?.requests.length);
  $effect(() => { if (asking) untrack(() => onasked?.()); });
  $effect(() => { const on = viewing.length > 0; untrack(() => onwatched?.(on)); });
  const ready = $derived(now && now.tailscale === "ok" && (skipped || (now.screenAllowed && now.inputAllowed)));
  /** The one thing to do next. Later steps wait their turn. */
  const step = $derived(!now ? 0 : now.tailscale !== "ok" ? 1 : !now.screenAllowed ? 2 : 3);
  const android = $derived(now?.os === "android");
  const it = $derived(android ? "phone" : "computer");
  const options = $derived<[keyof Permissions, string, string][]>(android ? [
    ["view", "See the screen", ""],
    ["control", "Tap and type", ""],
    ["clipboard", "Copy text to this phone", ""],
  ] : [
    ["view", "See the screen", ""],
    ["control", "Use the mouse and keyboard", ""],
    ["commands", "Run commands", "Opens a terminal with your full access to this computer."],
    ["clipboard", "Copy and paste", "Can read what you’ve copied on this computer."],
    ["files", "Send files here", "They arrive in Downloads."],
  ]);
  const minutes = (t: number) => {
    const m = Math.round((Date.now() / 1000 - t) / 60);
    return m < 2 ? "just now" : m < 60 ? `${m} minutes ago` : m < 2880 ? `${Math.round(m / 60)} hours ago` : `${Math.round(m / 1440)} days ago`;
  };
</script>

<main class="page">
  {#if onback}<button class="link back" onclick={onback}>Back to your devices</button>{/if}
  {#if !now}
    <p class="soft">{lost ? "Tandem isn’t running. Open it again to continue." : "Starting"}</p>
  {:else}
    {#each now.requests as r (r.id)}
      <section class="ask" aria-live="assertive">
        <h1>Let {r.name} use this {it}?</h1>
        <p>It will be able to see this screen and {android ? "tap and type on it" : "use the mouse and keyboard"}, even when you’re away. Only allow a device you know.</p>
        {#if !android}<label class="switch"><span>Also let it run commands</span><input type="checkbox" role="switch" bind:checked={commands} /></label>{/if}
        <label class="switch"><span>Link it with all my devices<small>Your linked devices can all use each other without asking again.</small></span><input type="checkbox" role="switch" bind:checked={link} /></label>
        <div class="pair">
          <button class="button quiet" onclick={() => act({ do: "deny", request: r.id })}>Don’t allow</button>
          <button class="button" onclick={() => { act({ do: "allow", request: r.id, link, permissions: { view: true, control: true, commands, clipboard: false, files: false } }); commands = false; link = true; }}>Allow</button>
        </div>
      </section>
    {/each}

    {#if viewing.length}
      <section class="live">
        <h1>{viewing.map((s) => s.name).join(" and ")} {viewing.length > 1 ? "are" : "is"} viewing this screen</h1>
        <button class="button stop wide" onclick={() => act({ do: "disconnect", session: null })}>Disconnect now</button>
      </section>
    {/if}

    {#if now.requests.length}
      <!-- A question about access deserves the whole window. -->
    {:else if !ready}
      <h1>Let’s get this {it} ready</h1>
      <ol>
        <li class={{ done: now.tailscale === "ok", later: false }}>
          <h2>Turn on Tailscale</h2>
          {#if now.tailscale !== "ok"}
            <p class="soft">
              {#if now.tailscale === "notInstalled"}Tailscale is a free app that connects your own devices privately. Install it here and on your {android ? "other device" : "phone"}, and sign in to both with the same account.
              {:else if now.tailscale === "signedOut"}Open Tailscale and sign in with the same account as your {android ? "other device" : "phone"}.
              {:else if now.tailscale === "stopped"}{android ? "Install or open Tailscale and switch it on, using the same account as your other device." : "Open Tailscale and switch it on."}
              {:else}Checking{/if}
            </p>
            {#if now.tailscale === "notInstalled"}<a class="button" href="https://tailscale.com/download" target="_blank" rel="noreferrer">Get Tailscale</a>{/if}
          {/if}
        </li>
        <li class={{ done: now.screenAllowed, later: step < 2 }}>
          <h2>Let Tandem show the screen</h2>
          {#if step === 2}
            <p class="soft">{android ? "Android asks every time you start sharing, and shows a notice until you stop. On newer phones, locking the phone stops it too." : now.os === "macos" ? "Your Mac will ask. Choose Open System Settings, switch on Tandem, then choose Quit & Reopen." : "Sign in to the desktop on this computer, then open Tandem there."}</p>
            {#if android || now.os === "macos"}<button class="button" onclick={() => act({ do: "askScreen" })}>{android ? "Start sharing" : "Open the setting"}</button>{/if}
          {/if}
        </li>
        <li class={{ done: now.inputAllowed, later: step < 3 }}>
          <h2>{android ? "Let Tandem tap and type" : "Let Tandem use the mouse and keyboard"}</h2>
          {#if step === 3}
            {#if now.os === "linux"}
              <p class="soft">This desktop doesn’t let Tandem use its mouse and keyboard, so your phone can look but not touch. To change that, sign out, choose a session called X11 or Xorg on the sign-in screen if there is one, and open Tandem again.</p>
            {:else}
              <p class="soft">{android ? "In the list that opens, choose Tandem and switch it on. Without this, others can look but not touch." : `${now.os === "macos" ? "Your Mac will ask. Choose Open System Settings, then switch on Tandem." : "Switch on Tandem in the list that opens."} Without this, your phone can look but not touch.`}</p>
              <button class="button" onclick={() => { act({ do: "askInput" }); tried = true; }}>Open the setting</button>
            {/if}
            {#if android && tried}
              <p class="soft">Did it say access was denied? Android does that to apps from outside the Play Store. Open <b>App info</b>, tap the three dots at the top, choose <b>Allow restricted settings</b>, then come back and try again.</p>
              <button class="button quiet" onclick={appInfo}>Open App info</button>
            {/if}
          {/if}
        </li>
      </ol>
      {#if now.tailscale === "ok" && now.screenAllowed}<button class="link" onclick={() => (skipped = true)}>Skip, I only want to look</button>{/if}
    {:else}
      {#if !viewing.length}
        <header>
          <h1>{now.enabled ? `${now.name} is ready` : "Connections are off"}</h1>
          <p class="soft">{!now.enabled ? "Nobody can connect until you turn this back on." : now.devices.length ? "Nobody is viewing this screen." : android ? "Add a computer or another phone to use this one from it." : "Add your phone to see and use this computer from anywhere."}</p>
        </header>
      {/if}

      {#if now.enabled}
        {#if now.code}
          <section class="code">
            <!-- Our own server draws this from a fresh random code. -->
            <div class="qr" role="img" aria-label="Square code to scan with the other device">{@html now.code.qr}</div>
            <div>
              <h2>{android ? "On the other device" : "Point your phone’s camera here"}</h2>
              <p class="soft">{android ? "In a web browser, open" : "Tailscale needs to be on. No camera? Open"} <b class="plain">{now.address}:48800</b> {android ? "" : "on your phone "}and enter</p>
              <p class="digits" aria-label={[...now.code.digits].join(" ")}>{now.code.digits.slice(0, 3)} {now.code.digits.slice(3)}</p>
              <button class="link" onclick={() => act({ do: "cancelCode" })}>Cancel</button>
            </div>
            {#if !android}<label class="switch"><span>Link it with all my devices<small>Your linked devices can all use each other without asking again. Changing this makes a new code.</small></span><input type="checkbox" role="switch" checked={now.code.link} onchange={(e) => act({ do: "newCode", link: e.currentTarget.checked })} /></label>{/if}
          </section>
        {:else}
          <button class={["button wide", { quiet: now.devices.length > 0 }]} onclick={() => act({ do: "newCode", link: true })}>Add a device</button>
        {/if}
      {/if}

      {#if now.links.length || now.devices.length}
      <details open={android}>
        <summary>Manage device access</summary>
      {#if now.links.length}
        <section>
          <h2>Linked devices</h2>
          <p class="soft">These and this {it} can all use each other without asking.</p>
          <ul>
            {#each now.links as l (l.addr)}
              <li>
                <div class="device"><b>{l.name}</b><button class="link" onclick={() => (parting = parting === l.addr ? "" : l.addr)}>Unlink</button></div>
                {#if parting === l.addr}
                  <div class="options">
                    <p class="soft">None of your linked devices will be able to use {l.name}, and it won’t be able to use them, until you connect it again.</p>
                    <button class="button quiet wide remove" onclick={() => { act({ do: "unlink", addr: l.addr }); parting = ""; }}>Unlink {l.name}</button>
                  </div>
                {/if}
              </li>
            {/each}
          </ul>
        </section>
      {/if}

      {#if now.devices.length}
        <section>
          <h2>Allowed devices</h2>
          <ul>
            {#each now.devices as d (d.id)}
              <li>
                <button class="device" aria-expanded={open === d.id} onclick={() => (open = open === d.id ? "" : d.id)}>
                  <b>{d.name}</b><span class="soft">{now.sessions.some((s) => s.grant === d.id) ? "Connected" : `Last used ${minutes(d.lastSeen)}`}</span>
                </button>
                {#if open === d.id}
                  <div class="options">
                    {#each options as [key, label, note] (key)}
                      <label class="switch"><span>{label}{#if note}<small>{note}</small>{/if}</span><input type="checkbox" role="switch" checked={d.permissions[key]} onchange={(e) => permit(d, { [key]: e.currentTarget.checked })} /></label>
                    {/each}
                    {#if d.linked}<p class="soft">To stop it using this {it}, unlink it above.</p>
                    {:else}<button class="button quiet wide remove" onclick={() => act({ do: "revoke", device: d.id })}>Remove {d.name}</button>{/if}
                  </div>
                {/if}
              </li>
            {/each}
          </ul>
        </section>
      {/if}

      </details>
      {/if}
      <label class="switch master"><span>Allow connections</span><input type="checkbox" role="switch" checked={now.enabled} onchange={(e) => act({ do: "enable", on: e.currentTarget.checked })} /></label>
      {#if now.openAtLogin !== null}<label class="switch"><span>Open when I sign in<small>So you can connect without starting Tandem first.</small></span><input type="checkbox" role="switch" checked={now.openAtLogin} onchange={(e) => act({ do: "openAtLogin", on: e.currentTarget.checked })} /></label>{/if}
      {#if !now.inputAllowed}<p class="soft">Looking only. <button class="link" onclick={() => (skipped = false)}>Finish setup</button></p>{/if}
    {/if}
    {#if lost}<p class="bad" role="alert">Tandem stopped answering. Open it again to continue.</p>{/if}
  {/if}
  {#if !onback}<Updates />{/if}
</main>

<style>
  summary { cursor: pointer; font-weight: 600; padding: 0.65rem 0; }
  details section { margin-top: 1rem; }
  main { display: grid; gap: 1.5rem; }
  .back { justify-self: start; }
  header, section { display: grid; gap: 0.6rem; }
  section { gap: 0.9rem; }
  .ask, .code { background: var(--surface); padding: 1.4rem; border-radius: 24px; }
  .live { background: var(--live-wash); padding: 1.4rem; border-radius: 24px; }
  .pair { display: grid; grid-template-columns: 1fr 1fr; gap: 0.7rem; }
  .code { grid-template-columns: 180px 1fr; align-items: center; gap: 1.4rem; }
  .code .switch { grid-column: 1 / -1; text-align: left; }
  .qr { background: #fff; padding: 8px; border-radius: 14px; }
  .qr :global(svg) { display: block; width: 100%; height: auto; }
  .digits { font-size: 2rem; font-weight: 700; letter-spacing: 0.06em; font-variant-numeric: tabular-nums; }
  .plain { user-select: all; color: var(--ink); }
  ol, ul { list-style: none; padding: 0; margin: 0; display: grid; gap: 0.6rem; }
  ol { counter-reset: step; }
  ol li { counter-increment: step; background: var(--surface); border-radius: var(--radius); padding: 1.1rem 1.2rem 1.1rem 3.6rem; position: relative; display: grid; gap: 0.7rem; justify-items: start; }
  ol li::before { content: counter(step); position: absolute; left: 1.1rem; top: 1rem; width: 1.7rem; height: 1.7rem; border-radius: 50%; display: grid; place-items: center; background: var(--sunken); font-weight: 650; font-size: 0.9rem; }
  ol li.done, ol li.later { color: var(--soft); }
  ol li.done::before { content: "✓"; background: var(--ink); color: var(--ground); }
  a.button { text-decoration: none; }
  ul li { background: var(--surface); border-radius: var(--radius); }
  .device { width: 100%; min-height: 60px; padding: 0.9rem 1.2rem; display: flex; flex-wrap: wrap; justify-content: space-between; align-items: baseline; gap: 0 1rem; text-align: left; }
  .device b { overflow-wrap: anywhere; }
  .options { padding: 0 1.2rem 1.2rem; display: grid; gap: 0.2rem; }
  .remove { margin-top: 0.7rem; color: var(--bad); }
  .switch { display: flex; align-items: center; justify-content: space-between; gap: 1rem; min-height: 52px; cursor: pointer; }
  .switch span { display: grid; }
  .switch small { color: var(--soft); }
  .master { border-top: 1px solid var(--line); padding-top: 0.8rem; font-weight: 600; }
  input[role="switch"] { appearance: none; flex: none; width: 52px; height: 32px; margin: 0; border-radius: 16px; background: var(--line); position: relative; cursor: pointer; transition: background 160ms; }
  input[role="switch"]::after { content: ""; position: absolute; top: 3px; left: 3px; width: 26px; height: 26px; border-radius: 50%; background: #fff; box-shadow: 0 1px 3px rgb(0 0 0 / 0.3); transition: translate 160ms var(--ease); }
  input[role="switch"]:checked { background: var(--ink); }
  input[role="switch"]:checked::after { translate: 20px 0; background: var(--ground); }
  @media (max-width: 480px) { .code { grid-template-columns: 1fr; justify-items: center; text-align: center; } .qr { width: 200px; } }
</style>
