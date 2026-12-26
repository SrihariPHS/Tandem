<script lang="ts">
  import { untrack } from "svelte";
  import Icon from "./Icon.svelte";
  import Sheet from "./Sheet.svelte";
  import { sendFile } from "./lib/api";
  import { connectionTo } from "./lib/connection.svelte";
  import { Gestures, layout, type Mode } from "./lib/gestures";
  import { keyboard } from "./lib/keyboard.svelte";
  import { eventsFor, press, RealKeys, terminalBytes, textChange } from "./lib/keys";
  import { bars, copyText, keepAwake, tap } from "./lib/native";
  import { paired } from "./lib/paired.svelte";
  import { pointer } from "./lib/pointer.svelte";

  let { id, onswitch, onhome }: { id: string; onswitch: (id: string) => void; onhome: () => void } = $props();

  const computer = untrack(() => paired.get(id))!;
  const connection = connectionTo(computer);
  const name = $derived(paired.get(id)?.name ?? computer.name);
  const may = $derived(connection.info?.permissions);
  const live = $derived(connection.status === "ready");
  const touch = $derived(!!may?.control && !!connection.info?.inputAllowed);

  let stage: HTMLDivElement;
  let video: HTMLVideoElement;
  let still: HTMLCanvasElement;
  let typer: HTMLTextAreaElement;

  let place = $state({ left: 0, top: 0, width: 0, height: 0 });
  let zoom = $state(1);
  let showing = $state(false);
  let stale = $state(false);
  let panel = $state<"" | "devices" | "more" | "clipboard">("");
  let typing = $state(false);
  let held = $state<string[]>([]);
  let toast = $state("");
  let sending = $state<number>();
  let clipText = $state("");

  $effect(() => {
    document.title = name;
    return () => { document.title = "Tandem"; };
  });

  /* Window: with a mouse and keyboard there is nothing to touch, so one slim bar does it all. */

  const desk = $derived(pointer.mouse);
  let full = $state(false);
  /** In full screen the bar waits behind a small tab, never over the other screen's own menus. */
  let shown = $state(false);
  let leaving: ReturnType<typeof setTimeout> | undefined;
  const reveal = () => { clearTimeout(leaving); shown = true; };
  const conceal = () => { clearTimeout(leaving); leaving = setTimeout(() => (shown = false), 700); };
  function fullscreen() {
    (document.fullscreenElement ? document.exitFullscreen() : document.documentElement.requestFullscreen()).catch(() => {});
  }
  /** Keys belong to the other screen again as soon as a button has done its job. */
  const act = (f: () => void) => (e: MouseEvent) => { (e.currentTarget as HTMLElement).blur(); f(); };

  /* Picture */

  type Picture = "auto" | "sharp" | "saver";
  let picture = $state<Picture>((localStorage.getItem("tandem.picture") as Picture) ?? "auto");
  let mode = $state<Mode>((localStorage.getItem("tandem.touch") as Mode) ?? "touch");

  const gestures = new Gestures((e) => may?.control && connection.input(e), () => arrange(), tap);
  /** A phone shown here is touched like a phone, and has its own buttons. */
  const phone = computer.os === "android";
  gestures.mode = untrack(() => (phone ? "direct" : mode));
  const buttons = [["GoBack", "back", "Back"], ["GoHome", "home", "Home"], ["AppSwitch", "recent", "Recent"]] as const;

  /** Asks for exactly the detail this screen can show at this zoom, no more. */
  function quality() {
    const edge = Math.max(place.width, place.height, 640) * devicePixelRatio;
    if (picture === "saver") return { maxEdge: Math.min(1280, Math.round(edge)), fps: 15, kbps: 1500 };
    // Steps, so a pinch doesn't reconfigure the encoder on every frame.
    const steps = Math.ceil(edge / 480) * 480;
    return { maxEdge: Math.min(picture === "sharp" ? 5120 : 3840, picture === "sharp" ? steps * 2 : steps), fps: 60, kbps: picture === "sharp" ? 60_000 : 20_000 };
  }

  function arrange() {
    if (!stage) return;
    gestures.box = { width: stage.clientWidth, height: stage.clientHeight };
    place = layout(gestures.box, gestures.picture, gestures.view);
    zoom = gestures.view.zoom;
  }

  function sized() {
    if (!video.videoWidth) return;
    gestures.picture = { width: video.videoWidth, height: video.videoHeight };
    gestures.setView(gestures.view);
  }

  /** Told twice: a Mac app's web view never reports a video frame as shown. */
  function firstFrame() {
    if (!video.videoWidth || !connection.picture) return;
    sized();
    showing = true;
    stale = false;
    // Said once, to someone holding the phone upright in front of a wide screen.
    if (!desk && !phone && !localStorage.getItem("tandem.touchHint")) {
      localStorage.setItem("tandem.touchHint", "1");
      toast = "Tap once to click. Hold and drag to move.";
    } else if (innerWidth < 500 && innerHeight > innerWidth && video.videoWidth > video.videoHeight && !localStorage.getItem("tandem.turned")) {
      localStorage.setItem("tandem.turned", "1");
      toast = "Turn your phone sideways for a bigger picture, or pinch to zoom in.";
    }
  }

  // Lets the first real picture replace the black that came before it.
  $effect(() => {
    if (!connection.picture) return;
    const t = setTimeout(firstFrame, 150);
    return () => clearTimeout(t);
  });

  /** Keeps the last picture on screen while reconnecting instead of going black. */
  function freeze() {
    if (!video?.videoWidth || !showing || stale) return;
    still.width = video.videoWidth;
    still.height = video.videoHeight;
    still.getContext("2d")!.drawImage(video, 0, 0);
    stale = true;
  }

  // Untracked: reacting to the connection's own state would start the picture twice.
  $effect(() => {
    connection.beforeDrop = freeze;
    untrack(() => connection.watch(quality()));
    return () => { connection.beforeDrop = undefined; connection.unwatch(); };
  });
  $effect(() => {
    bars(true);
    return () => bars(false);
  });
  $effect(() => {
    keepAwake(connection.status === "ready");
    return () => keepAwake(false);
  });
  $effect(() => {
    const s = connection.stream;
    if (!s || video.srcObject === s) return;
    untrack(freeze);
    video.srcObject = s;
    video.play().catch(() => {});
    video.requestVideoFrameCallback(firstFrame);
  });
  $effect(() => { if (connection.status !== "ready") untrack(freeze); });
  $effect(() => {
    void [place.width, place.height, picture];
    const t = setTimeout(() => connection.setQuality(quality()), 250);
    return () => clearTimeout(t);
  });
  $effect(() => {
    const r = new ResizeObserver(() => { arrange(); gestures.setView(gestures.view); });
    r.observe(stage);
    return () => r.disconnect();
  });
  $effect(() => { localStorage.setItem("tandem.picture", picture); });
  $effect(() => { localStorage.setItem("tandem.touch", mode); if (!phone) gestures.mode = mode; });
  $effect(() => {
    if (!connection.notice) return;
    toast = connection.notice;
    connection.notice = "";
  });
  $effect(() => {
    if (!toast) return;
    const t = setTimeout(() => (toast = ""), 3000 + toast.length * 45);
    return () => clearTimeout(t);
  });

  /* Pointer */

  const point = (e: PointerEvent | WheelEvent) => {
    const r = stage.getBoundingClientRect();
    return [e.clientX - r.left, e.clientY - r.top] as const;
  };
  const mouse = (e: PointerEvent, k: "move" | "down" | "up") => {
    const at = gestures.at(...point(e));
    gestures.cursor = at;
    if (!may?.control) return;
    if (k === "move") connection.input({ k, ...at });
    else if (e.button <= 2) connection.input({ k, b: e.button as 0 | 1 | 2, ...at });
  };
  function pointerdown(e: PointerEvent) {
    e.preventDefault();
    stage.setPointerCapture(e.pointerId);
    if (e.pointerType === "mouse") mouse(e, "down");
    else gestures.down(e.pointerId, ...point(e));
  }
  function pointermove(e: PointerEvent) {
    if (e.pointerType === "mouse") mouse(e, "move");
    else gestures.move(e.pointerId, ...point(e));
  }
  function pointerup(e: PointerEvent) {
    if (e.pointerType === "mouse") mouse(e, "up");
    else gestures.up(e.pointerId);
  }
  $effect(() => {
    // Svelte's wheel listeners are passive; this one has to stop page zoom.
    const wheel = (e: WheelEvent) => {
      e.preventDefault();
      if (e.ctrlKey) gestures.zoomAt(...point(e), Math.exp(-e.deltaY / 100));
      else if (may?.control) connection.input({ k: "scroll", dx: e.deltaX, dy: e.deltaY });
    };
    stage.addEventListener("wheel", wheel, { passive: false });
    return () => stage.removeEventListener("wheel", wheel);
  });

  /* Typing */

  const SEED = " ".repeat(32); // Something for Backspace to delete.
  let before = SEED;
  function reseed() { typer.value = before = SEED; typer.setSelectionRange(SEED.length, SEED.length); }
  function openKeyboard() { typing = true; reseed(); typer.focus(); }
  function type() {
    if (terminal !== undefined) shell?.focus();
    else if (typing) typer.blur();
    else openKeyboard();
  }
  function typed(e: Event) {
    const now = typer.value;
    for (const ev of eventsFor(textChange(before, now), held)) connection.input(ev);
    before = now;
    held = [];
    if (!(e as InputEvent).isComposing && (now.length > 400 || now.length < 8)) reseed();
  }
  function key(code: string) {
    if (terminal !== undefined) connection.type(terminal, terminalBytes(code, held));
    else for (const e of press(code, held)) connection.input(e);
    held = [];
  }
  const toggle = (m: string) => (held = held.includes(m) ? held.filter((h) => h !== m) : [...held, m]);

  const real = new RealKeys();
  /** A real keyboard goes straight through, shortcuts included. */
  function hardware(e: KeyboardEvent, d: boolean) {
    if (panel || terminal !== undefined || !may?.control || !e.code || e.isComposing || e.key === "Unidentified" || e.keyCode === 229) return;
    if (e.target === typer && !["Escape", "Tab", "Enter"].includes(e.code) && !e.code.startsWith("Arrow") && !e.metaKey && !e.ctrlKey && !e.altKey) return;
    e.preventDefault();
    for (const out of real.key(e, d)) connection.input(out);
  }
  /** Switching to another window hides the key coming up, so let go now. */
  function letGo() {
    gestures.cancel();
    for (const out of real.release()) connection.input(out);
  }

  const command = computer.os === "macos" ? { code: "MetaLeft", label: "⌘" } : { code: "MetaLeft", label: computer.os === "windows" ? "Win" : "Super" };
  const modifiers = phone ? [] : [{ code: "ControlLeft", label: "ctrl" }, { code: "AltLeft", label: computer.os === "macos" ? "⌥" : "alt" }, { code: "ShiftLeft", label: "⇧" }, command];
  const extra = [["Escape", "esc"], ["Tab", "tab"], ["ArrowLeft", "←"], ["ArrowDown", "↓"], ["ArrowUp", "↑"], ["ArrowRight", "→"], ["Delete", "del"]] as const;

  /* Commands */

  let terminal = $state<number>();
  let shell = $state<{ focus(): void }>();
  // xterm is only loaded by people who use it.
  const TerminalView = import.meta.env.SSR ? undefined : () => import("./Terminal.svelte");
  function openCommands() {
    typing = false;
    const existing = connection.info?.terminals.at(-1);
    if (existing) terminal = existing.id;
    else newTerminal();
  }
  function newTerminal() {
    connection.openTerminal(80, 24, (t) => {
      connection.info?.terminals.push({ id: t, title: `Terminal ${t}` });
      terminal = t;
    });
  }
  function exited(t: number) {
    if (connection.info) connection.info.terminals = connection.info.terminals.filter((i) => i.id !== t);
    terminal = connection.info?.terminals.at(-1)?.id;
  }

  /* Sharing */

  async function files(list: FileList | null) {
    for (const f of list ?? []) {
      sending = 0;
      try {
        toast = `Saved “${await sendFile(computer, f, (p) => (sending = p))}” in Downloads on ${name}.`;
      } catch (e) {
        toast = e instanceof Error ? e.message : "The file didn’t arrive.";
      }
    }
    sending = undefined;
  }
  function copyHere() {
    const area = document.querySelector<HTMLTextAreaElement>("#clip")!;
    if (copyText(clipText, area)) toast = "Copied to this device.";
  }
  $effect(() => { if (connection.clip !== undefined) clipText = connection.clip; });

  /** Wayland desktops ask the person sitting there which screen to share, every time. */
  let slow = $state(false);
  $effect(() => {
    if (computer.os !== "linux" || connection.status !== "ready" || (showing && !stale)) return;
    const t = setTimeout(() => (slow = true), 3000);
    return () => { clearTimeout(t); slow = false; };
  });

  const waiting = $derived(
    connection.status === "connecting" ? `Connecting to ${name}` : connection.status === "lost" ? "Reconnecting" : !showing || stale ? "Opening the screen" : "",
  );
</script>

<svelte:document onfullscreenchange={() => { full = !!document.fullscreenElement; shown = false; }} />
<svelte:window onkeydown={(e) => hardware(e, true)} onkeyup={(e) => hardware(e, false)} onblur={letGo} />

<div class={["viewer", { keyboardUp: keyboard.up, desk, full }]}>
  {#if desk}
    {#if full}<button class="tab" aria-label="Show controls" onpointerenter={reveal} onclick={reveal}></button>{/if}
    <!-- svelte-ignore a11y_no_static_element_interactions -->
    <div class={["bar", { shown: !full || shown || panel }]} role="toolbar" aria-label="Controls" tabindex="-1" onpointerenter={reveal} onpointerleave={conceal}>
      <button onclick={act(() => (panel = "devices"))} aria-label="Devices" title="Switch device or display"><Icon name={phone ? "phone" : "computer"} size={18} /><b>{name}</b><Icon name="down" size={14} /></button>
      <span class="gap"></span>
      {#if phone}{#each buttons as [code, icon, label] (code)}<button disabled={!live || !touch} title={label} onclick={act(() => { for (const e of press(code, [])) connection.input(e); })}><Icon name={icon} size={18} /><span>{label}</span></button>{/each}{/if}
      {#if may?.commands}<button class={{ on: terminal !== undefined }} disabled={!live} title="Commands" onclick={act(() => (terminal === undefined ? openCommands() : (terminal = undefined)))}><Icon name="commands" size={18} /><span>Commands</span></button>{/if}
      {#if may?.clipboard}<button disabled={!live} title="Copy and paste" onclick={act(() => (panel = "clipboard"))}><Icon name="clipboard" size={18} /><span>Copy and paste</span></button>{/if}
      {#if may?.files}<label title="Send files"><Icon name="send" size={18} /><span>Send files</span><input type="file" multiple onchange={(e) => { files(e.currentTarget.files); e.currentTarget.value = ""; e.currentTarget.blur(); }} /></label>{/if}
      {#if zoom > 1.01}<button title="Show the whole screen" onclick={act(() => gestures.setView({ zoom: 1, x: 0, y: 0 }))}>Fit</button>{/if}
      <button title="Options" onclick={act(() => (panel = "more"))}><Icon name="more" size={18} /><span>Options</span></button>
      {#if document.fullscreenEnabled}<button title={full ? "Leave full screen" : "Full screen"} onclick={act(fullscreen)}><Icon name={full ? "window" : "full"} size={18} /><span>{full ? "Leave full screen" : "Full screen"}</span></button>{/if}
      <button class="end" title="Disconnect" onclick={() => { if (full) fullscreen(); connection.close(); onhome(); }}><Icon name="close" size={18} /><span>Disconnect</span></button>
    </div>
  {/if}
  <div class="stage" bind:this={stage} role="application" aria-label="Screen of {name}" oncontextmenu={(e) => e.preventDefault()}
    onpointerdown={pointerdown} onpointermove={pointermove} onpointerup={pointerup} onpointercancel={() => gestures.cancel()}>
    <!-- svelte-ignore a11y_media_has_caption -->
    <video bind:this={video} muted playsinline autoplay disablepictureinpicture onresize={sized} onloadeddata={firstFrame} class={{ waiting: !showing }}
      style:left="{place.left}px" style:top="{place.top}px" style:width="{place.width}px" style:height="{place.height}px"></video>
    <canvas bind:this={still} hidden={!stale} style:left="{place.left}px" style:top="{place.top}px" style:width="{place.width}px" style:height="{place.height}px"></canvas>
  </div>

  {#if connection.status === "ended"}
    <div class="cover">
      <h1>Disconnected</h1>
      <p>{connection.ended}</p>
      <button class="button" onclick={onhome}>Your devices</button>
      {#if paired.get(id)}<button class="button dim" onclick={() => onswitch(id)}>Connect again</button>{/if}
    </div>
  {:else if connection.info && !connection.info.permissions.view}
    <div class="cover"><h1>Viewing is off</h1><p>Turn on <b>See the screen</b> for this device in Tandem on {name}.</p></div>
  {:else if connection.info && !connection.info.screenAllowed && connection.status === "ready"}
    <div class="cover">
      {#if phone}<h1>{name} isn’t being shared</h1><p>On that phone, open Tandem, choose <b>This phone</b>, then <b>Start sharing</b>. This page will carry on after that.</p>
      {:else}<h1>{name} needs one more step</h1><p>Open Tandem on that computer and follow <b>Let Tandem show the screen</b>. This page will carry on after that.</p>{/if}
    </div>
  {:else if live && connection.refused}
    <div class="cover"><h1>{name} did not share its screen</h1><p>Someone there needs to choose which screen to share.</p><button class="button" onclick={() => connection.askAgain()}>Ask again</button></div>
  {:else if waiting}
    <div class="wait" role="status"><span class="spin"></span>{waiting}{#if slow}<p>{name} may be asking which screen to share. Choose it there to carry on.</p>{/if}</div>
  {/if}

  {#if live && showing && may?.control && !touch}
    <p class="look" role="status">You can look, but not touch yet. On {name}, open Tandem and follow <b>{phone ? "Let Tandem tap and type" : "Let Tandem use the mouse and keyboard"}</b>.</p>
  {/if}
  {#if toast && connection.status !== "ended"}<div class="toast" role="status">{toast}</div>{/if}
  {#if sending !== undefined}<progress value={sending} aria-label="Sending file"></progress>{/if}

  {#if terminal !== undefined && TerminalView}
    <section class="terminal" aria-label="Commands on {name}">
      <header>
        <div class="tabs">
          {#each connection.info?.terminals ?? [] as t (t.id)}
            <button class={{ on: t.id === terminal }} onclick={() => (terminal = t.id)}>{t.title}</button>
          {/each}
          <button aria-label="New terminal" onclick={newTerminal}><Icon name="plus" size={18} /></button>
        </div>
        <button aria-label="End this terminal" onclick={() => terminal !== undefined && connection.closeTerminal(terminal)}>End</button>
        <button aria-label="Hide commands" onclick={() => (terminal = undefined)}><Icon name="down" /></button>
      </header>
      {#await TerminalView() then T}
        {#key terminal}<T.default bind:this={shell} {connection} id={terminal} onexit={() => exited(terminal!)} />{/key}
      {/await}
    </section>
  {/if}

  {#if !desk && (typing || terminal !== undefined)}
    <!-- Buttons must not take focus, or the phone's keyboard would close. -->
    <div class="keys" role="toolbar" aria-label="Extra keys" tabindex="-1" onpointerdown={(e) => e.preventDefault()}>
      <div class="run">
      {#each modifiers as m (m.code)}<button class={{ on: held.includes(m.code) }} aria-pressed={held.includes(m.code)} onclick={() => toggle(m.code)}>{m.label}</button>{/each}
      {#each extra as [code, label] (code)}<button onclick={() => key(code)}>{label}</button>{/each}
      {#if held.includes("ControlLeft")}{#each ["KeyC", "KeyD", "KeyZ"] as c (c)}<button onclick={() => key(c)}>{c.slice(3)}</button>{/each}{/if}
      </div>
      {#if keyboard.up}<button aria-label="Hide the keyboard" onclick={() => (document.activeElement as HTMLElement)?.blur()}><Icon name="down" size={20} /></button>{/if}
    </div>
  {/if}

  {#if !desk}<nav aria-label="Controls">
    <button onclick={() => (panel = "devices")}><Icon name="screens" /><span>Devices</span></button>
    <button class={{ on: typing }} disabled={!live || (terminal === undefined && !touch)} onclick={type}><Icon name="keyboard" /><span>Type</span></button>
    {#if phone}{#each buttons as [code, icon, label] (code)}<button disabled={!live || !touch} onclick={() => { for (const e of press(code, [])) connection.input(e); }}><Icon name={icon} /><span>{label}</span></button>{/each}{/if}
    {#if may?.commands}<button class={{ on: terminal !== undefined }} disabled={!live} onclick={() => (terminal === undefined ? openCommands() : (terminal = undefined))}><Icon name="commands" /><span>Commands</span></button>{/if}
    {#if zoom > 1.01}<button onclick={() => gestures.setView({ zoom: 1, x: 0, y: 0 })}><b>{zoom.toFixed(1)}×</b><span>Fit</span></button>{/if}
    <button onclick={() => (panel = "more")}><Icon name="more" /><span>More</span></button>
  </nav>{/if}

  <textarea class="typer" bind:this={typer} oninput={typed} onblur={() => (typing = false)} autocapitalize="off" autocomplete="off" spellcheck="false" tabindex="-1" aria-label="Type on {name}"></textarea>
</div>

{#if panel === "devices"}
  <Sheet title="Devices" menu={desk ? "left" : undefined} onclose={() => (panel = "")}>
    <div class="rows">
      {#each paired.list as p (p.id)}
        <button class="row" aria-current={p.id === id} onclick={() => (p.id === id ? (panel = "") : onswitch(p.id))}><Icon name="computer" /><span>{p.name}</span>{#if p.id === id}<Icon name="check" size={20} />{/if}</button>
      {/each}
    </div>
    {#if (connection.info?.displays.length ?? 0) > 1}
      <h2>Displays on {name}</h2>
      <div class="rows">
        {#each connection.info?.displays ?? [] as d (d.id)}
          <button class="row" aria-current={d.id === connection.display} onclick={() => { connection.showDisplay(d.id); panel = ""; }}><Icon name="screens" /><span>{d.name}</span>{#if d.id === connection.display}<Icon name="check" size={20} />{/if}</button>
        {/each}
      </div>
    {/if}
    <button class="button quiet wide" onclick={onhome}>All devices</button>
  </Sheet>
{:else if panel === "more"}
  <Sheet title={desk ? "Options" : name} menu={desk ? "right" : undefined} onclose={() => (panel = "")}>
    {#if !phone && (!desk || navigator.maxTouchPoints > 0)}<fieldset>
      <legend>Touch</legend>
      <label><input type="radio" bind:group={mode} value="touch" /><span><b>Tap the screen</b><small>Tap to click, drag to move around, hold to pick something up.</small></span></label>
      <label><input type="radio" bind:group={mode} value="trackpad" /><span><b>Use as a trackpad</b><small>Slide to move the pointer. Best for small targets.</small></span></label>
    </fieldset>{/if}
    <fieldset>
      <legend>Picture</legend>
      <label><input type="radio" bind:group={picture} onchange={() => connection.forgetStrain()} value="auto" /><span><b>Automatic</b><small>Adjusts to your connection.</small></span></label>
      <label><input type="radio" bind:group={picture} onchange={() => connection.forgetStrain()} value="sharp" /><span><b>Sharpest</b><small>For small text on good Wi‑Fi.</small></span></label>
      <label><input type="radio" bind:group={picture} onchange={() => connection.forgetStrain()} value="saver" /><span><b>Save data and battery</b><small>Smaller and less smooth.</small></span></label>
    </fieldset>
    <div class="rows">
      {#if !desk && may?.clipboard}<button class="row" onclick={() => (panel = "clipboard")}><span>{phone ? `Copy text to ${name}` : "Copy and paste between devices"}</span><Icon name="next" size={20} /></button>{/if}
      {#if !desk && may?.files}<label class="row"><span>Send files to {name}</span><input type="file" multiple onchange={(e) => { files(e.currentTarget.files); panel = ""; }} /></label>{/if}
    </div>
    {#if !may?.clipboard || (!phone && (!may?.commands || !may?.files))}<p class="soft">{phone ? `To copy text to ${name}, open Tandem there and allow it for this device.` : `To allow more from this device, such as commands or files, open Tandem on ${name}.`}</p>{/if}
    {#if !desk}<button class="button stop wide" onclick={() => { connection.close(); onhome(); }}>Disconnect</button>{/if}
  </Sheet>
{:else if panel === "clipboard"}
  <Sheet title="Copy and paste" menu={desk ? "right" : undefined} onclose={() => (panel = "")}>
    <textarea id="clip" class="field" rows="5" bind:value={clipText} placeholder="Paste or type here" aria-label="Text to share"></textarea>
    <button class="button wide" disabled={!clipText} onclick={() => { connection.copyTo(clipText); panel = ""; }}>Put this on {name}’s clipboard</button>
    {#if !phone}<button class="button quiet wide" onclick={() => connection.copyFrom()}>Get what’s copied on {name}</button>{/if}
    {#if clipText}<button class="button quiet wide" onclick={copyHere}>Copy to this device</button>{/if}
  </Sheet>
{/if}

<style>
  .viewer { position: fixed; inset: 0; height: 100dvh; display: flex; flex-direction: column; background: #000; color: #f2f3f4; color-scheme: dark; }
  .viewer.keyboardUp { bottom: auto; top: var(--shift); height: var(--visible); }
  .keyboardUp nav { display: none; }
  .keyboardUp .terminal { height: calc(100% - 60px - var(--safe-top)); }
  .stage { flex: 1; position: relative; overflow: hidden; touch-action: none; cursor: default; min-height: 0; margin-top: var(--safe-top); }
  video, canvas { position: absolute; max-width: none; pointer-events: none; object-fit: fill; }
  /* Some browsers draw a play button of their own before the first frame. */
  video.waiting { opacity: 0; }
  canvas { opacity: 0.45; }
  .cover, .wait { position: absolute; inset: 0 0 72px; display: grid; place-content: center; justify-items: center; gap: 1rem; padding: 1.5rem; text-align: center; }
  .cover { background: rgb(16 18 20 / 0.94); }
  .cover p { max-width: 26rem; color: #a2a9b0; }
  .cover .button { background: #f2f3f4; color: #15181b; }
  .cover .button.dim { background: #25292d; color: #f2f3f4; }
  .wait { pointer-events: none; font-weight: 600; text-shadow: 0 1px 6px #000; }
  .bar { display: flex; align-items: center; gap: 2px; height: 44px; padding: 0 6px; background: #15181b; color: #c4c9ce; font-size: 0.84rem; flex: none; user-select: none; -webkit-user-select: none; }
  .bar button, .bar label { height: 32px; display: inline-flex; align-items: center; gap: 7px; padding: 0 10px; border-radius: 8px; white-space: nowrap; cursor: pointer; }
  .bar :is(button, label):hover { background: #25292d; color: #fff; }
  .bar button.on { background: #2c3135; color: #fff; }
  .bar button:disabled { opacity: 0.4; background: none; cursor: default; }
  .bar b { font-weight: 620; color: #f2f3f4; max-width: 16rem; overflow: hidden; text-overflow: ellipsis; }
  .bar .end:hover { background: #ff7a40; color: #1a0d06; }
  .bar input { position: absolute; opacity: 0; width: 1px; pointer-events: none; }
  .bar label:focus-within { outline: 2px solid #a2a9b0; }
  .gap { flex: 1; }
  @media (max-width: 960px) { .bar span:not(.gap) { display: none; } }
  .full .bar { position: absolute; z-index: 4; top: 8px; left: 50%; width: max-content; max-width: calc(100% - 16px); border-radius: 13px; box-shadow: 0 10px 34px rgb(0 0 0 / 0.5); translate: -50% -64px; visibility: hidden; transition: translate 180ms var(--ease), visibility 180ms; }
  .full .bar.shown { translate: -50% 0; visibility: visible; }
  .tab { position: absolute; z-index: 3; top: 0; left: 50%; translate: -50% 0; width: 76px; height: 11px; border-radius: 0 0 9px 9px; background: rgb(21 24 27 / 0.72); }
  .tab::after { content: ""; position: absolute; inset: 4px 24px auto; height: 3px; border-radius: 2px; background: #c4c9ce; }
  .desk :is(.cover, .wait) { inset: 44px 0 0; }
  .desk .look { top: 56px; }
  .desk .toast { bottom: 24px; }
  .desk .terminal { top: auto; bottom: 0; height: min(46%, 26rem); border-top: 1px solid #2c3135; }
  .wait p { max-width: 24rem; font-weight: 400; color: #c4c9ce; }
  nav { display: flex; justify-content: space-around; padding: 6px 8px calc(6px + var(--safe-bottom)); background: #15181b; }
  nav button { padding: 0 6px; display: grid; justify-items: center; align-content: center; gap: 1px; min-width: 60px; min-height: 52px; border-radius: 13px; font-size: 0.72rem; color: #c4c9ce; }
  nav button:active { background: #25292d; }
  nav button.on { color: #fff; background: #2c3135; }
  nav button:disabled { opacity: 0.35; }
  nav b { height: 24px; line-height: 24px; font-size: 1rem; }
  .keys { display: flex; gap: 6px; padding: 8px; background: #1a1d20; }
  .run { display: flex; gap: 6px; flex: 1; min-width: 0; overflow-x: auto; border-radius: 10px; scrollbar-width: none; }
  .keys button { min-width: 46px; height: 44px; padding: 0 12px; border-radius: 10px; background: #2c3135; font-size: 0.95rem; flex: none; }
  .keys button.on { background: #f2f3f4; color: #15181b; }
  .typer { position: absolute; bottom: 0; left: 0; width: 1px; height: 1px; padding: 0; border: 0; opacity: 0; resize: none; }
  .look { position: absolute; left: 50%; translate: -50% 0; top: calc(12px + var(--safe-top)); width: max-content; max-width: min(30rem, calc(100% - 2rem)); padding: 0.7rem 1.1rem; border-radius: 14px; background: #25292d; color: #f2f3f4; text-wrap: balance; text-align: center; pointer-events: none; z-index: 2; }
  .toast { position: absolute; left: 50%; translate: -50% 0; bottom: calc(84px + var(--safe-bottom)); width: max-content; max-width: calc(100% - 2rem); padding: 0.7rem 1.1rem; border-radius: 14px; background: #f2f3f4; color: #15181b; z-index: 3; }
  progress { position: absolute; top: var(--safe-top); width: 100%; height: 4px; accent-color: #f2f3f4; }
  .terminal { position: absolute; inset: var(--safe-top) 0 auto; height: calc(100% - 128px - var(--safe-bottom) - var(--safe-top)); display: grid; grid-template-rows: auto minmax(0, 1fr); background: #101214; z-index: 2; }
  .terminal header { display: flex; align-items: center; gap: 4px; padding: 4px 6px; background: #1a1d20; }
  .terminal header button { min-height: 44px; min-width: 44px; padding: 0 10px; border-radius: 10px; display: inline-grid; place-items: center; font-size: 0.9rem; }
  .tabs { display: flex; flex: 1; overflow-x: auto; scrollbar-width: none; }
  .tabs .on { background: #2c3135; }
  .rows { display: grid; gap: 1px; border-radius: var(--radius); overflow: hidden; background: var(--line); }
  .row { display: flex; align-items: center; gap: 0.9rem; min-height: 56px; padding: 0.6rem 1rem; background: var(--surface); text-align: left; cursor: pointer; }
  .row span { flex: 1; overflow-wrap: anywhere; }
  .row input { position: absolute; opacity: 0; width: 1px; }
  .row:focus-within { outline: 3px solid var(--soft); outline-offset: -3px; }
  fieldset { border: 0; margin: 0; padding: 0; display: grid; gap: 1px; border-radius: var(--radius); }
  legend { font-weight: 650; padding: 0 0 0.5rem; }
  fieldset label { display: flex; gap: 0.9rem; align-items: center; padding: 0.7rem 1rem; background: var(--surface); }
  fieldset label:first-of-type { border-radius: var(--radius) var(--radius) 0 0; }
  fieldset label:last-of-type { border-radius: 0 0 var(--radius) var(--radius); }
  fieldset input { width: 22px; height: 22px; accent-color: var(--ink); flex: none; }
  fieldset span { display: grid; }
  fieldset b { font-weight: 600; }
  small { color: var(--soft); font-size: 0.88rem; }
  textarea.field { resize: vertical; }
</style>
