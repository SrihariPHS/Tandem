<script lang="ts">
  import { version } from "../../apps/desktop/tauri.conf.json";
  import { checkUpdate, releases } from "./lib/updates";
  import { canShare, updateSettings } from "./lib/native";
  let status = $state<"idle" | "checking" | "done" | "failed">("idle");
  let update = $state<string | null>(null);
  async function check() {
    status = "checking";
    try {
      update = await checkUpdate(version);
      status = "done";
    } catch { status = "failed"; }
  }
</script>

<section aria-label="Software updates">
  <div>
    <span class="soft">Tandem {version}</span>
    <button class="link" disabled={status === "checking"} onclick={check}>{status === "checking" ? "Checking…" : status === "idle" ? "Check for updates" : "Check again"}</button>
  </div>
  {#if canShare}<button class="link" onclick={updateSettings}>Automatic updates</button>{/if}
  <p role="status">
    {#if status === "failed"}
      Couldn’t reach GitHub.
      <a href={releases} target={canShare ? "_self" : "_blank"} rel="noreferrer">Browse releases</a>
    {:else if status === "done"}
      {#if update}
        <a href="{releases}/tag/{update}" target={canShare ? "_self" : "_blank"} rel="noreferrer">Get Tandem {update.slice(1)} on GitHub</a>
        <br />Finish any open sessions before installing.
      {:else}
        Tandem is up to date.
      {/if}
    {/if}
  </p>
</section>

<style>
  div { display: flex; align-items: center; justify-content: space-between; flex-wrap: wrap; gap: 0.5rem; }
  p:empty { display: none; }
  a { color: inherit; text-underline-offset: 0.2em; }
</style>
