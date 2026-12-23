<script lang="ts">
  import { FitAddon } from "@xterm/addon-fit";
  import { Terminal } from "@xterm/xterm";
  import "@xterm/xterm/css/xterm.css";
  import { untrack } from "svelte";
  import type { Connection } from "./lib/connection.svelte";

  let { connection, id, onexit }: { connection: Connection; id: number; onexit: () => void } = $props();
  let box: HTMLDivElement;
  let term: Terminal | undefined;

  export const focus = () => term?.focus();

  $effect(() => {
    const live = id;
    return untrack(() => {
      const t = (term = new Terminal({ fontSize: 14, cursorBlink: false, scrollback: 5000, theme: { background: "#101214", foreground: "#f2f3f4" }, fontFamily: "ui-monospace, Menlo, Consolas, monospace" }));
      const fit = new FitAddon();
      t.loadAddon(fit);
      t.open(box);
      fit.fit();
      t.onData((d) => connection.type(live, d));
      t.onResize(({ cols, rows }) => connection.resizeTerminal(live, cols, rows));
      // An empty frame means a full replay follows.
      connection.attachTerminal(live, t.cols, t.rows, (d) => (d.length ? t.write(d) : t.reset()), onexit);
      const watch = new ResizeObserver(() => fit.fit());
      watch.observe(box);
      t.focus();
      return () => {
        watch.disconnect();
        connection.detachTerminal(live);
        t.dispose();
      };
    });
  });

  // Reconnecting attaches at a default size, so say the real one again.
  $effect(() => {
    if (connection.status === "ready" && term) connection.resizeTerminal(id, term.cols, term.rows);
  });
</script>

<div class="term" bind:this={box}></div>

<style>
  .term { height: 100%; padding: 0.5rem 0.6rem 0; background: #101214; overflow: hidden; }
</style>
