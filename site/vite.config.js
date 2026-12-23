import { defineConfig } from "vite";
export default defineConfig({ base: "./", build: { target: ["safari16.4", "chrome111"], assetsInlineLimit: 0, modulePreload: { polyfill: false }, rollupOptions: { input: ["index.html", "privacy.html"] } } });
