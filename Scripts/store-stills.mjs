// The store's things as cut-out pictures (App/Assets.xcassets/Store), and the shirts turning round for Apple TV
// (Config/tvOS/store-*-turn.mov, HEVC with alpha), after a change in website/src/store. Needs Google Chrome, ffmpeg and the
// website's packages (npm ci in website): node Scripts/store-stills.mjs
import { execFileSync, spawn } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const root = resolve(import.meta.dirname, ".."), site = process.env.WEBSITE_MODULES ?? resolve(root, "website/node_modules"), work = mkdtempSync(join(tmpdir(), "store-stills-"));
const { build } = createRequire(import.meta.url)(join(site, "esbuild"));
await build({ entryPoints: [resolve(root, "website/src/store/still.ts")], outfile: join(work, "still.js"), bundle: true, format: "iife", target: "es2022", nodePaths: [site], loader: { ".webp": "dataurl" }, logLevel: "warning" });
writeFileSync(join(work, "still.html"), '<!doctype html><meta charset="utf-8"><body><script src="still.js"></script>');
const port = 9300 + Math.floor(Math.random() * 600), sleep = (ms) => new Promise((done) => setTimeout(done, ms));
const chrome = spawn("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", ["--headless=new", `--remote-debugging-port=${port}`, `--user-data-dir=${join(work, "profile")}`, "--no-first-run", `file://${join(work, "still.html")}`], { stdio: "ignore" });
try {
  let page;
  for (let i = 0; i < 75 && !page; i++) { await sleep(200); page = await fetch(`http://127.0.0.1:${port}/json/list`).then((r) => r.json()).then((list) => list.find((t) => t.type === "page"), () => null); }
  const socket = new WebSocket(page.webSocketDebuggerUrl);
  await new Promise((done) => (socket.onopen = done));
  const ask = (expression) => new Promise((done) => { socket.onmessage = ({ data }) => done(JSON.parse(data).result?.result?.value); socket.send(JSON.stringify({ id: 1, method: "Runtime.evaluate", params: { returnByValue: true, awaitPromise: true, expression } })); });
  let made;
  for (let i = 0; i < 150 && !made; i++) { await sleep(200); made = await ask("globalThis.made"); }
  if (!made || made.problem) throw new Error(made?.problem ?? "No pictures");
  for (const [name, picture] of Object.entries(made)) {
    const folder = resolve(root, `App/Assets.xcassets/Store/store-${name}.imageset`);
    mkdirSync(folder, { recursive: true });
    writeFileSync(join(folder, `store-${name}.png`), Buffer.from(picture.split(",")[1], "base64"));
    writeFileSync(join(folder, "Contents.json"), JSON.stringify({ images: [{ filename: `store-${name}.png`, idiom: "universal" }], info: { author: "xcode", version: 1 } }, null, 2) + "\n");
  }
  writeFileSync(resolve(root, "App/Assets.xcassets/Store/Contents.json"), JSON.stringify({ info: { author: "xcode", version: 1 } }, null, 2) + "\n");
  for (const name of ["shirt", "bundle"]) {
    for (let from = 0; from < 240; from += 20) {
      const pictures = await ask(`turning.${name}(${from})`);
      pictures.forEach((picture, i) => writeFileSync(join(work, `${name}-${String(from + i).padStart(3, "0")}.png`), Buffer.from(picture.split(",")[1], "base64")));
    }
    execFileSync("ffmpeg", ["-v", "error", "-y", "-framerate", "60", "-i", join(work, `${name}-%03d.png`), "-vf", "scale=out_color_matrix=bt709,format=bgra", "-c:v", "hevc_videotoolbox", "-alpha_quality", "0.9", "-b:v", "3M", "-tag:v", "hvc1", "-color_primaries", "bt709", "-color_trc", "iec61966-2-1", "-colorspace", "bt709", "-movflags", "+faststart", resolve(root, `Config/tvOS/store-${name}-turn.mov`)]);
  }
  console.log(Object.keys(made).join(", "));
} finally {
  chrome.kill();
  await sleep(500);
  rmSync(work, { recursive: true, force: true, maxRetries: 5 });
}
