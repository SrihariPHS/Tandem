import { svelte } from "@sveltejs/vite-plugin-svelte";
import { defineConfig } from "vite";

export default defineConfig({
  plugins: [svelte()],
  // Relative paths, so the same files work from a computer and inside the phone apps.
  base: "./",
  build: { target: ["safari16.4", "chrome111"], modulePreload: { polyfill: false } },
});
