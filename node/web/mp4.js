// Fragmented-MP4 muxer for live H.264, used where WebCodecs is unavailable
// (browsers only expose it on https or localhost; MediaSource works on plain
// http too, e.g. a phone opening a computer by its LAN address).
const MP4 = (() => {
  const u32 = (n) => [(n >>> 24) & 255, (n >>> 16) & 255, (n >>> 8) & 255, n & 255];
  const u16 = (n) => [(n >>> 8) & 255, n & 255];
  const str = (s) => [...s].map((c) => c.charCodeAt(0));

  function box(type, ...parts) {
    const bytes = parts.map((p) => (p instanceof Uint8Array ? p : Uint8Array.from(p)));
    const size = 8 + bytes.reduce((n, p) => n + p.length, 0);
    const out = new Uint8Array(size);
    out.set([...u32(size), ...str(type)]);
    let o = 8;
    for (const p of bytes) { out.set(p, o); o += p.length; }
    return out;
  }
  const full = (type, version, flags, ...parts) => box(type, [version, ...u32(flags).slice(1)], ...parts);

  // Annex-B -> NAL units.
  function nals(b) {
    const out = [];
    let start = -1;
    for (let i = 0; i + 2 < b.length; i++) {
      if (b[i] === 0 && b[i + 1] === 0 && b[i + 2] === 1) {
        if (start >= 0) out.push(b.subarray(start, b[i - 1] === 0 ? i - 1 : i));
        start = i + 3;
        i += 2;
      }
    }
    if (start >= 0) out.push(b.subarray(start));
    return out;
  }

  // Reads coded width/height from an SPS (handles cropping and scaling lists).
  function spsSize(sps) {
    const rb = [];
    for (let i = 0; i < sps.length; i++) {
      if (i >= 2 && sps[i] === 3 && sps[i - 1] === 0 && sps[i - 2] === 0) continue;
      rb.push(sps[i]);
    }
    let pos = 8; // skip NAL header
    const bit = () => (rb[pos >> 3] >> (7 - (pos++ & 7))) & 1;
    const bits = (n) => { let v = 0; while (n--) v = (v << 1) | bit(); return v; };
    const ue = () => { let z = 0; while (!bit() && z < 32) z++; return (1 << z) - 1 + bits(z); };
    const se = () => { const v = ue(); return v & 1 ? (v + 1) / 2 : -v / 2; };
    const profile = bits(8); bits(16); ue();
    let chroma = 1;
    if ([100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].includes(profile)) {
      chroma = ue(); if (chroma === 3) bit();
      ue(); ue(); bit();
      if (bit()) for (let i = 0; i < (chroma !== 3 ? 8 : 12); i++) if (bit()) {
        let last = 8, next = 8;
        for (let j = 0; j < (i < 6 ? 16 : 64); j++) { if (next) next = (last + se() + 256) % 256; last = next || last; }
      }
    }
    ue();
    const poc = ue();
    if (poc === 0) ue();
    else if (poc === 1) { bit(); se(); se(); const n = ue(); for (let i = 0; i < n; i++) se(); }
    ue(); bit();
    const wMbs = ue() + 1, hMaps = ue() + 1, frameMbsOnly = bit();
    if (!frameMbsOnly) bit();
    bit();
    let cl = 0, cr = 0, ct = 0, cb = 0;
    if (bit()) { cl = ue(); cr = ue(); ct = ue(); cb = ue(); }
    const cx = chroma === 0 ? 1 : 2, cy = (chroma === 1 ? 2 : 1) * (2 - frameMbsOnly);
    return { width: wMbs * 16 - (cl + cr) * cx, height: (2 - frameMbsOnly) * hMaps * 16 - (ct + cb) * cy };
  }

  function codec(sps) {
    return "avc1." + [sps[1], sps[2], sps[3]].map((v) => v.toString(16).padStart(2, "0")).join("");
  }

  function init(sps, pps, width, height) {
    const matrix = [...u32(0x10000), ...u32(0), ...u32(0), ...u32(0), ...u32(0x10000), ...u32(0), ...u32(0), ...u32(0), ...u32(0x40000000)];
    const avcC = box("avcC", [1, sps[1], sps[2], sps[3], 0xff, 0xe1, ...u16(sps.length)], sps, [1, ...u16(pps.length)], pps);
    const avc1 = box("avc1", [0, 0, 0, 0, 0, 0, 0, 1, ...new Array(16).fill(0), ...u16(width), ...u16(height),
      ...u32(0x480000), ...u32(0x480000), ...u32(0), ...u16(1), ...new Array(32).fill(0), ...u16(0x18), 0xff, 0xff], avcC);
    return new Uint8Array([
      ...box("ftyp", str("isom"), u32(0x200), str("isomiso6avc1mp41")),
      ...box("moov",
        full("mvhd", 0, 0, [...u32(0), ...u32(0), ...u32(1000), ...u32(0), ...u32(0x10000), ...u16(0x100), ...new Array(10).fill(0), ...matrix, ...new Array(24).fill(0), ...u32(2)]),
        box("trak",
          full("tkhd", 0, 3, [...u32(0), ...u32(0), ...u32(1), ...u32(0), ...u32(0), ...new Array(8).fill(0), ...u16(0), ...u16(0), ...u16(0), ...u16(0), ...matrix, ...u32(width << 16), ...u32(height << 16)]),
          box("mdia",
            full("mdhd", 0, 0, [...u32(0), ...u32(0), ...u32(90000), ...u32(0), 0x55, 0xc4, 0, 0]),
            full("hdlr", 0, 0, [...u32(0), ...str("vide"), ...new Array(12).fill(0), ...str("Tandem"), 0]),
            box("minf",
              full("vmhd", 0, 1, new Array(8).fill(0)),
              box("dinf", full("dref", 0, 0, u32(1), full("url ", 0, 1))),
              box("stbl",
                full("stsd", 0, 0, u32(1), avc1),
                full("stts", 0, 0, u32(0)), full("stsc", 0, 0, u32(0)),
                full("stsz", 0, 0, [...u32(0), ...u32(0)]), full("stco", 0, 0, u32(0)))))),
        box("mvex", full("trex", 0, 0, [...u32(1), ...u32(1), ...u32(0), ...u32(0), ...u32(0)]))),
    ]);
  }

  // One sample per fragment: lowest latency, and MediaSource is fine with it.
  function fragment(seq, dts, duration, nalList, key) {
    let len = 0;
    for (const n of nalList) len += 4 + n.length;
    const mdat = new Uint8Array(8 + len);
    mdat.set([...u32(8 + len), ...str("mdat")]);
    let o = 8;
    for (const n of nalList) { mdat.set(u32(n.length), o); mdat.set(n, o + 4); o += 4 + n.length; }
    const hi = Math.floor(dts / 2 ** 32), lo = dts >>> 0;
    const trun = (offset) => full("trun", 0, 0x701, [...u32(1), ...u32(offset), ...u32(duration), ...u32(len), ...u32(key ? 0x02000000 : 0x01010000)]);
    const build = (offset) => box("moof", full("mfhd", 0, 0, u32(seq)),
      box("traf", full("tfhd", 0, 0x020000, u32(1)), full("tfdt", 1, 0, [...u32(hi), ...u32(lo)]), trun(offset)));
    const size = build(0).length;
    const moof = build(size + 8);
    const out = new Uint8Array(moof.length + mdat.length);
    out.set(moof);
    out.set(mdat, moof.length);
    return out;
  }

  return { nals, spsSize, codec, init, fragment };
})();
