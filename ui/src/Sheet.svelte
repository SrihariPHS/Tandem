<script lang="ts">
  import type { Snippet } from "svelte";
  let { title, onclose, children }: { title: string; onclose: () => void; children: Snippet } = $props();
  let dialog: HTMLDialogElement;
  $effect(() => dialog.showModal());
</script>

<!-- A native dialog brings focus handling, Escape and the Android back gesture. -->
<dialog bind:this={dialog} {onclose} onclick={(e) => e.target === dialog && dialog.close()} aria-label={title}>
  <div class="body">
    <header><h2>{title}</h2><button class="button quiet" onclick={() => dialog.close()}>Done</button></header>
    {@render children()}
  </div>
</dialog>

<style>
  dialog {
    margin: auto auto var(--keyboard, 0); width: min(100%, 34rem); max-width: 100%; max-height: calc(var(--visible, 100dvh) * 0.88); padding: 0; border: 0;
    border-radius: 24px 24px 0 0; background: var(--ground); color: var(--ink); overscroll-behavior: contain;
    transition: translate 260ms var(--ease), margin-bottom 200ms var(--ease);
  }
  @starting-style { dialog[open] { translate: 0 100%; } }
  dialog::backdrop { background: rgb(0 0 0 / 0.45); }
  .body { padding: 1.1rem 1.25rem calc(var(--safe-bottom) + 1.25rem); display: grid; gap: 1.1rem; }
  header { display: flex; align-items: center; justify-content: space-between; position: sticky; top: 0; z-index: 1; margin: -1.1rem -1.25rem 0; padding: 1.1rem 1.25rem 0.5rem; background: var(--ground); }
  header .button { min-height: 44px; padding: 0.4rem 1rem; }
  @media (min-width: 700px) { dialog { margin: auto auto max(var(--keyboard, 0px), 7dvh); border-radius: 24px; } }
</style>
