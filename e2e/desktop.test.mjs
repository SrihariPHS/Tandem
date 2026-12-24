// The whole path on a real desktop: see an actual window, click it, type into it,
// drag, copy, and read the result back from the program that received it.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { after, before, test } from "node:test";
import { ALL, BASE, browser, Host, phone, sleep } from "./harness.mjs";

const dir = mkdtempSync(join(tmpdir(), "tandem-desk-")), file = join(dir, "typed.txt");
let host, b, p, app;

/** A plain green window with a text box, using what each system already has. */
function open() {
  if (process.env.WAYLAND_DISPLAY) {
    return spawn("foot", ["-o", "colors.background=00ff00", "-o", "colors.foreground=000000", "-W", "80x24", "sh", "-c", `cat > ${file}`], { stdio: "inherit" });
  }
  if (process.platform === "linux") {
    return spawn("xterm", ["-bg", "#00ff00", "-fg", "black", "-fa", "Monospace", "-geometry", "100x30+100+100", "-e", "sh", "-c", `cat > ${file}`], { stdio: "inherit" });
  }
  const script = join(dir, "w.ps1");
  writeFileSync(script, `Add-Type -AssemblyName System.Windows.Forms
$f = New-Object Windows.Forms.Form; $f.StartPosition = 'Manual'; $f.Left = 100; $f.Top = 100; $f.Width = 640; $f.Height = 480; $f.TopMost = $true
$t = New-Object Windows.Forms.TextBox; $t.Multiline = $true; $t.Dock = 'Fill'; $t.BackColor = [Drawing.Color]::Lime
$t.Add_TextChanged({ [IO.File]::WriteAllText('${file.replaceAll("\\", "\\\\")}', $t.Text) }); $f.Controls.Add($t); [Windows.Forms.Application]::Run($f)`);
  return spawn("powershell", ["-ExecutionPolicy", "Bypass", "-File", script], { stdio: "inherit" });
}
const green = () => p.evaluate(() => {
  const v = document.querySelector("video"), c = document.createElement("canvas");
  if (!v || v.videoWidth < 64) return null;
  c.width = v.videoWidth; c.height = v.videoHeight;
  const x = c.getContext("2d");
  x.drawImage(v, 0, 0);
  const d = x.getImageData(0, 0, c.width, c.height).data;
  let n = 0, sx = 0, sy = 0;
  for (let i = 0; i < d.length; i += 16) if (d[i + 1] > 180 && d[i] < 90 && d[i + 2] < 90) { n++; sx += (i / 4) % c.width; sy += Math.floor(i / 4 / c.width); }
  const r = v.getBoundingClientRect();
  return n > 500 ? { x: r.left + (sx / n / c.width) * r.width, y: r.top + (sy / n / c.height) * r.height } : null;
});
const until = async (f, what) => { for (let i = 0; i < 100; i++) { const r = await f(); if (r) return r; await sleep(100); } throw new Error("timed out: " + what + "\n" + host.log); };
const typed = () => (existsSync(file) ? readFileSync(file, "utf8").replaceAll("\r", "") : "");

before(async () => {
  app = open();
  host = await new Host().start();
  b = await browser();
  p = await phone(b, true);
  await p.goto(`${BASE}/#${(await host.code(ALL)).url.split("#")[1]}`);
});
after(async () => {
  if (p) await p.screenshot({ path: process.env.TANDEM_SHOT ?? join(dir, "end.png") }).catch(() => {});
  app?.kill();
  await b?.close();
  await host?.destroy();
});

test("the real window is visible and a tap lands in it", async () => {
  const at = await until(green, "the green window");
  await p.touchscreen.tap(at.x, at.y);
  await sleep(500);
});

test("typing on the phone keyboard reaches the program", async () => {
  await p.getByRole("button", { name: "Type" }).click();
  await p.keyboard.insertText("hello from the phone");
  await p.keyboard.press("Enter");
  await until(() => typed().includes("hello from the phone"), "typed text, got: " + JSON.stringify(typed()));
});

test("accents and symbols survive", async () => {
  await p.keyboard.insertText("café £5 {x} @home");
  await p.keyboard.press("Enter");
  await until(() => typed().includes("café £5 {x} @home"), "symbols, got: " + JSON.stringify(typed()));
});

test("clipboard goes both ways", async () => {
  await p.getByRole("button", { name: "More" }).click();
  await p.getByRole("button", { name: /Copy and paste/ }).click();
  const box = p.getByLabel("Text to share");
  await box.fill("shared words");
  await p.getByRole("button", { name: /Put this on/ }).click();
  await p.getByText("Copied to").waitFor();
  // The sheet steps aside so that can be read.
  await p.getByRole("button", { name: "More" }).click();
  await p.getByRole("button", { name: /Copy and paste/ }).click();
  await box.fill("");
  await p.getByRole("button", { name: /Get what/ }).click();
  await until(async () => (await box.inputValue()) === "shared words", "clipboard text");
});

test("the hardware or software path in use", async () => {
  console.log("# " + JSON.stringify(await p.evaluate(() => window.hostStats())));
  assert.deepEqual(p.errors, []);
});
