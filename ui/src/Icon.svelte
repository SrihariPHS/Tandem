<script lang="ts">
  const paths = {
    back: "M15 5l-7 7 7 7",
    next: "M9 5l7 7-7 7",
    screens: "M3 6.5A1.5 1.5 0 014.5 5h11A1.5 1.5 0 0117 6.5v7a1.5 1.5 0 01-1.5 1.5h-11A1.5 1.5 0 013 13.5zM20.5 9v8.5A1.5 1.5 0 0119 19H8",
    keyboard: "M4.5 6h15A1.5 1.5 0 0121 7.5v9a1.5 1.5 0 01-1.5 1.5h-15A1.5 1.5 0 013 16.5v-9A1.5 1.5 0 014.5 6zM7 10h.01M10.3 10h.01M13.7 10h.01M17 10h.01M8 14h8",
    commands: "M5 7l5 5-5 5M12.5 17H19",
    more: "M6 12h.01M12 12h.01M18 12h.01",
    home: "M12 5.5a6.5 6.5 0 100 13 6.5 6.5 0 000-13z",
    recent: "M7.5 6h9A1.5 1.5 0 0118 7.5v9a1.5 1.5 0 01-1.5 1.5h-9A1.5 1.5 0 016 16.5v-9A1.5 1.5 0 017.5 6z",
    close: "M6 6l12 12M18 6L6 18",
    plus: "M12 5v14M5 12h14",
    computer: "M4.5 5h15A1.5 1.5 0 0121 6.5v8a1.5 1.5 0 01-1.5 1.5h-15A1.5 1.5 0 013 14.5v-8A1.5 1.5 0 014.5 5zM9 20h6M12 16v4",
    phone: "M8.5 3h7A1.5 1.5 0 0117 4.5v15a1.5 1.5 0 01-1.5 1.5h-7A1.5 1.5 0 017 19.5v-15A1.5 1.5 0 018.5 3zM11 18h2",
    check: "M5 12.5l4.5 4.5L19 7.5",
    full: "M9 4H5.5A1.5 1.5 0 004 5.5V9M15 4h3.5A1.5 1.5 0 0120 5.5V9M9 20H5.5A1.5 1.5 0 014 18.5V15M15 20h3.5a1.5 1.5 0 001.5-1.5V15",
    window: "M4 9h3.5A1.5 1.5 0 009 7.5V4M20 9h-3.5A1.5 1.5 0 0115 7.5V4M4 15h3.5A1.5 1.5 0 019 16.5V20M20 15h-3.5a1.5 1.5 0 00-1.5 1.5V20",
    clipboard: "M9 5H6.5A1.5 1.5 0 005 6.5v12A1.5 1.5 0 006.5 20h11a1.5 1.5 0 001.5-1.5v-12A1.5 1.5 0 0017.5 5H15M9 3.5h6v3H9z",
    send: "M12 16V4M7 9l5-5 5 5M5 20h14",
    down: "M6 9l6 6 6-6",
  } as const;
  let { name, size = 24 }: { name: keyof typeof paths; size?: number } = $props();
</script>

<svg width={size} height={size} viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width={name === "more" ? 3 : 1.9} stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d={paths[name]} /></svg>
