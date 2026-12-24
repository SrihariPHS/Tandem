<script lang="ts">
  import { call, hello, pair, Problem, type Hello } from "./lib/api";
  import { paired } from "./lib/paired.svelte";

  let { addr, code, onpaired, onback, token }: { /** This computer’s settings key, when it can let the other device in too. */ token?: string; addr: string; code?: string | undefined; onpaired: (id: string) => void; onback?: (() => void) | undefined } = $props();

  let about = $state<Hello>();
  let step = $state<"start" | "asking" | "code">("start");
  let digits = $state("");
  let both = $state(true);
  let problem = $state("");
  let abort: AbortController | undefined;
  const kind = $derived(about?.os === "android" ? "phone" : "computer");

  async function find() {
    problem = "";
    try {
      about = await hello(addr);
      if (code) await connect(code);
    } catch (e) {
      problem = e instanceof Problem ? e.message : "Something went wrong. Try again.";
    }
  }

  async function connect(using?: string) {
    problem = "";
    step = using ? step : "asking";
    abort = new AbortController();
    try {
      const computer = await pair(addr, using, abort.signal);
      paired.put(computer);
      if (token && both) await call("127.0.0.1", "/api/admin/do", { token, body: { do: "link", devices: [{ addr: computer.addr, id: computer.id, name: computer.name, os: computer.os }] } }).catch(() => {});
      onpaired(computer.id);
    } catch (e) {
      if (abort.signal.aborted) return;
      digits = "";
      step = e instanceof Problem && (e.code === "needsCode" || e.code === "badCode") ? "code" : "start";
      if (!(e instanceof Problem && e.code === "needsCode")) problem = e instanceof Problem ? e.message : "Something went wrong. Try again.";
    }
  }

  function cancel() {
    abort?.abort();
    step = "start";
  }

  $effect(() => {
    find();
    return () => abort?.abort();
  });
</script>

<main class="page">
  {#if onback}<button class="link" onclick={onback}>Back to your devices</button>{/if}
  <div class="middle">
    {#if !about}
      {#if problem}
        <h1>This device isn’t answering</h1>
        <p class="soft">{problem}</p>
        <button class="button wide" onclick={find}>Try again</button>
      {:else}
        <p class="soft seek" role="status"><span class="spin"></span>Looking for the device</p>
      {/if}
    {:else if step === "asking"}
      <h1>Now go to {about.name}</h1>
      <p class="soft">It’s asking whether to let this device in. Choose <b>Allow</b> there, and this page will carry on by itself.</p>
      <span class="spin" role="status" aria-label="Waiting for an answer"></span>
      <button class="button quiet wide" onclick={cancel}>Cancel</button>
    {:else if step === "code"}
      <h1>Enter the code</h1>
      <p class="soft">In Tandem on {about.name}, choose <b>Add a device</b>. It shows six numbers.</p>
      <form onsubmit={(e) => { e.preventDefault(); connect(digits); }}>
        <!-- svelte-ignore a11y_autofocus -->
        <input class="field code" bind:value={digits} inputmode="numeric" autocomplete="one-time-code" maxlength="7" aria-label="Six-digit code" autofocus />
        <button class="button wide" disabled={digits.replace(/\D/g, "").length < 6}>Connect</button>
      </form>
      <button class="link" onclick={() => { step = "start"; problem = ""; }}>I don’t have a code</button>
    {:else}
      <h1>Connect to {about.name}</h1>
      <p class="soft">See and use this {kind} from here. Someone needs to say yes on the {kind}, just this once.</p>
      {#if token}<label class="both"><input type="checkbox" bind:checked={both} /><span>Let {about.name} and my linked devices use this computer too</span></label>{/if}
      <button class="button wide" onclick={() => connect()}>Ask to connect</button>
      <button class="link" onclick={() => (step = "code")}>I have a code</button>
    {/if}
    {#if about && problem}<p class="bad" role="alert">{problem}</p>{/if}
  </div>
</main>

<style>
  main { min-height: var(--visible, 100dvh); display: grid; grid-template-rows: auto 1fr; justify-items: start; }
  .middle { grid-row: 2; align-self: center; width: 100%; display: grid; gap: 1.1rem; justify-items: start; padding-bottom: 8dvh; }
  .seek { display: flex; align-items: center; gap: 0.7rem; }
  form { width: 100%; display: grid; gap: 0.8rem; }
  .both { display: flex; gap: 0.8rem; align-items: center; min-height: 48px; cursor: pointer; }
  .both input { flex: none; width: 24px; height: 24px; margin: 0; accent-color: var(--ink); }
  .code { font-size: 2rem; letter-spacing: 0.3em; text-align: center; font-variant-numeric: tabular-nums; }
</style>
