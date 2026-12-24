// Optional real Chromium smoke for the standalone page. No HTTP server.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { pathToFileURL } from "node:url";

const require = createRequire(import.meta.url);
const { chromium } = require(process.env.ECHO_PLAYWRIGHT_MODULE || "playwright");
const echo = resolve("zig-out/bin", process.platform === "win32" ? "echo.exe" : "echo");
const dir = mkdtempSync(join(tmpdir(), "echo-browser-ui-"));
let browser;
function record(name, ...opts) {
  const path = join(dir, name);
  execFileSync(echo, ["record", "--out", path, ...opts], { timeout: 20_000 });
  return path;
}

try {
  const clean = record("baseline.echo", "--format", "1");
  const changed = record("comparison.echo", "--format", "2", "--reverse-tie-at", "6");
  const large = record("paged.echo", "--ticks", "145", "--jobs", "2");
  const launch = { headless: true };
  if (process.env.ECHO_CHROMIUM_EXECUTABLE) launch.executablePath = process.env.ECHO_CHROMIUM_EXECUTABLE;
  else if (process.env.ECHO_CHROMIUM_CHANNEL) launch.channel = process.env.ECHO_CHROMIUM_CHANNEL;
  browser = await chromium.launch(launch);
  const context = await browser.newContext({ offline: true, viewport: { width: 1440, height: 1200 } });
  const page = await context.newPage();
  const network = [];
  const errors = [];
  page.on("request", (request) => {
    if (/^https?:/.test(request.url())) network.push(request.url());
  });
  page.on("pageerror", (error) => errors.push(error.message));
  await page.goto(pathToFileURL(resolve("zig-out/share/echo-viewer.html")).href);
  await page.waitForFunction(() => document.querySelector("#boot").textContent.includes("Reader ready"));

  const bytes = readFileSync(clean);
  const suspicious = "<em>synthetic marker.echo";
  await page.locator("#left-file").setInputFiles({ name: suspicious, mimeType: "application/octet-stream", buffer: bytes });
  await page.waitForFunction(() => document.querySelector("#left-events").children.length > 0);
  assert.equal(await page.locator("#left-name").textContent(), suspicious);
  assert.equal(await page.locator("#left-name em").count(), 0);
  assert.ok(await page.locator("#left-events .checkpoint").count());

  await page.locator("#right-file").setInputFiles(changed);
  await page.locator("#compare").click();
  await page.waitForFunction(() => document.querySelector("#comparison-status").textContent === "First mismatch at tick 6");
  await page.waitForFunction(() => document.querySelector('#left-events tr.mismatch[data-tick="6"]') &&
    document.querySelector('#right-events tr.mismatch[data-tick="6"]'));
  if (process.env.ECHO_BROWSER_SCREENSHOT) {
    await page.locator("#left-file").setInputFiles(clean);
    await page.locator("#compare").click();
    await page.waitForFunction(() => document.querySelector('#left-events tr.mismatch[data-tick="6"]') &&
      document.querySelector('#right-events tr.mismatch[data-tick="6"]'));
    await page.screenshot({ path: process.env.ECHO_BROWSER_SCREENSHOT });
  }

  await page.locator("#right-file").setInputFiles({ name: "truncated.echo", mimeType: "application/octet-stream", buffer: readFileSync(changed).subarray(0, -2) });
  await page.waitForFunction(() => document.querySelector("#right-status").dataset.state === "incomplete");
  assert.equal(await page.locator("#compare").isDisabled(), true);

  await page.locator("#right-file").setInputFiles(resolve("fixtures/bad-checksum-middle.echo"));
  await page.waitForFunction(() => document.querySelector("#right-status").dataset.state === "corrupt");
  assert.ok(await page.locator("#right-summary").textContent().then((s) => s.includes("First bad offset")));

  await page.locator("#left-file").setInputFiles(large);
  await page.waitForFunction(() => document.querySelector("#left-range").textContent.startsWith("1–100 of "));
  await page.locator("#left-next").click();
  await page.waitForFunction(() => document.querySelector("#left-range").textContent.startsWith("101–"));
  await page.locator("#left-clear").click();
  assert.equal(await page.locator("#left-events tr").count(), 0);
  assert.deepEqual(network, []);
  assert.deepEqual(errors, []);
  console.log("Offline Chromium: v1/v2 files, mismatch and jump, paging, cut/corrupt warnings, and inert names passed; zero HTTP(S) requests and zero page errors.");
} finally {
  await browser?.close();
  rmSync(dir, { recursive: true, force: true });
}
