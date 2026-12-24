import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { after, test } from "node:test";
import { fileURLToPath } from "node:url";

const page = readFileSync(resolve("zig-out/share/echo-viewer.html"), "utf8");
const match = page.match(/<script id="echo-wasm" type="application\/octet-stream">([A-Za-z0-9+/=]+)<\/script>/);
assert.ok(match, "standalone page must contain its wasm");
const wasm = new WebAssembly.Module(Buffer.from(match[1], "base64"));
const echo = resolve("zig-out/bin", process.platform === "win32" ? "echo.exe" : "echo");
const scratch = mkdtempSync(join(tmpdir(), "echo-browser-"));
after(() => rmSync(scratch, { recursive: true, force: true }));

function trace(name, ...args) {
  const file = join(scratch, name);
  execFileSync(echo, ["record", "--out", file, ...args], { timeout: 20_000 });
  return readFileSync(file);
}

function harness() {
  const core = new WebAssembly.Instance(wasm, {}).exports;
  const result = () => JSON.parse(new TextDecoder().decode(
    new Uint8Array(core.memory.buffer, core.responsePtr(), core.responseLen())
  ));
  return {
    core, result,
    load(slot, bytes) {
      const address = core.reserve(slot, bytes.length);
      assert.notEqual(address, 0);
      new Uint8Array(core.memory.buffer, address, bytes.length).set(bytes);
      core.open(slot);
      return result();
    },
    page(slot, start = 0) {
      core.page(slot, start);
      return result();
    },
    compare() {
      core.compare();
      return result();
    },
  };
}

test("offline package has static assets and no wasm host imports", () => {
  assert.deepEqual(WebAssembly.Module.imports(wasm), []);
  assert.ok(page.includes("connect-src 'none'"));
  assert.ok(page.includes("default-src 'none'"));
  assert.ok(page.includes("worker-src blob:"));
  assert.ok(!/<(?:script|link|iframe|img)[^>]+(?:src|href)=["']https?:/i.test(page));
  assert.ok(!page.includes("@@WASM@@"));
});

test("wasm reads both portable trace formats and shows checkpoints", () => {
  const b = harness();
  for (const major of ["1", "2"]) {
    const header = b.load(0, trace("closed-" + major + ".echo", "--format", major));
    assert.equal(header.major, Number(major));
    assert.equal(header.status, "complete");
    assert.equal(header.checkpoints, 12);
    assert.equal(header.final_tick, "11");
    assert.equal(header.digest_status, major === "2" ? "verified" : "none");
    const rows = b.page(0);
    assert.equal(rows.length, header.events);
    assert.equal(rows[0].tick, "0");
    const checkpoints = rows.filter((item) => item.class === "checkpoint");
    assert.equal(checkpoints.length, 12);
    assert.equal(checkpoints[0].preview.length, 64);
  }
});

test("incomplete and corrupt input show existing diagnostics and only verified rows", () => {
  const b = harness();
  const short = b.load(0, readFileSync("fixtures/truncated-payload.echo"));
  assert.equal(short.status, "incomplete");
  assert.equal(short.reason, "unverified_tail");
  assert.equal(b.page(0).length, short.events);

  const bad = b.load(1, readFileSync("fixtures/bad-checksum-middle.echo"));
  assert.equal(bad.status, "corrupt");
  assert.equal(bad.reason, "bad_checksum");
  assert.equal(b.page(1).length, bad.events);
  assert.ok(bad.first_bad_offset > 0);
  assert.equal(b.compare().status, "incomplete_or_corrupt");

  const empty = b.load(0, Buffer.alloc(0));
  assert.equal(empty.status, "corrupt");
  assert.equal(empty.reason, "short_file_header");
  assert.deepEqual(b.page(0), []);
});

test("pages verified events in order and compares full payloads across formats", () => {
  const b = harness();
  const length = b.load(0, trace("pages.echo", "--ticks", "130", "--jobs", "1")).events;
  assert.ok(length > b.core.pageSize());
  const p0 = b.page(0, 0);
  const p1 = b.page(0, b.core.pageSize());
  assert.equal(p0.length, 100);
  assert.equal(p1.length, length - 100);
  const last = p0.at(-1);
  const first = p1[0];
  assert.ok(BigInt(last.tick) < BigInt(first.tick) || last.tick === first.tick && last.ordinal < first.ordinal);
  assert.deepEqual(b.page(0, 4_294_967_295), []);

  const baseline = trace("comparison-1.echo", "--format", "1");
  b.load(0, baseline);
  b.load(1, trace("comparison-same.echo", "--format", "2"));
  assert.equal(b.compare().status, "match");

  b.load(1, trace("comparison-diff.echo", "--format", "2", "--reverse-tie-at", "6"));
  const divergence = b.compare();
  assert.equal(divergence.status, "mismatch");
  assert.equal(divergence.tick, "6");
  assert.equal(b.page(0, divergence.left_index)[0].tick, "6");
  assert.equal(b.page(1, divergence.right_index)[0].tick, "6");

  b.load(1, trace("comparison-orbit.echo", "--format", "2", "--demo", "orbit"));
  assert.equal(b.compare().status, "schema_mismatch");
});

test("rejects over-budget bytes and decoded size; clearing drops a previous trace", () => {
  const b = harness();
  const safe = trace("bound.echo", "--format", "2");
  assert.equal(b.load(0, safe).status, "complete");
  b.core.clear(0);
  assert.equal(b.page(0).error_code, "no_file");
  assert.equal(b.core.reserve(0, b.core.maxFileBytes() + 1), 0);
  assert.equal(b.result().error_code, "file_too_large");

  // Synthetic fixture footer with the announced decoded length above
  // the browser bound. The standard digest marks its framing as intact.
  const oversized = Buffer.from(safe);
  const footer = oversized.length - 56;
  const digest = footer + 20;
  oversized.writeBigUInt64LE(16n * 1024n * 1024n + 1n, footer + 12);
  createHash("sha256").update(oversized.subarray(0, digest)).update(oversized.subarray(digest + 32)).digest().copy(oversized, digest);
  assert.equal(b.load(0, oversized).error_code, "decoded_too_large");
  assert.equal(b.page(0).error_code, "no_file");
});

// The hosted workflow supplies the verified driver. Fail rather than quietly
// skipping the real-browser test if that setup is removed from GitHub Actions.
if (process.env.GITHUB_ACTIONS === "true" || process.env.ECHO_PLAYWRIGHT_MODULE) {
  test("tests/browser_ui.mjs runs the real Chromium viewer offline", () => {
    assert.ok(process.env.ECHO_PLAYWRIGHT_MODULE, "CI must provide the pinned Chromium test driver");
    const script = fileURLToPath(new URL("./browser_ui.mjs", import.meta.url));
    const output = execFileSync(process.execPath, [script], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "inherit"],
      timeout: 120_000,
    });
    assert.match(output, /^Offline Chromium: /m);
    process.stdout.write(output);
  });
}
