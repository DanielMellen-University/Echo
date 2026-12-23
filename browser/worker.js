"use strict";

let core;
const decoder = new TextDecoder("utf-8", { fatal: true });

function decodeResponse() {
  const bytes = new Uint8Array(core.memory.buffer, core.responsePtr(), core.responseLen());
  return JSON.parse(decoder.decode(bytes));
}

function checkedSlot(slot) {
  if (slot !== 0 && slot !== 1) throw new Error("Invalid trace slot.");
  return slot;
}

async function handle(message) {
  if (message.kind === "init") {
    if (core || !(message.module instanceof ArrayBuffer)) throw new Error("Invalid reader initialization.");
    const { instance } = await WebAssembly.instantiate(message.module, {});
    core = instance.exports;
    return { maxFileBytes: core.maxFileBytes(), pageSize: core.pageSize() };
  }
  if (!core) throw new Error("The reader is not ready.");
  if (message.kind === "load") {
    const slot = checkedSlot(message.slot);
    if (!(message.bytes instanceof ArrayBuffer) || message.bytes.byteLength > core.maxFileBytes()) {
      core.clear(slot);
      return { error_code: "file_too_large" };
    }
    const bytes = new Uint8Array(message.bytes);
    const ptr = core.reserve(slot, bytes.length);
    if (!ptr) return decodeResponse();
    // Memory can grow when reserve runs. Always obtain the current buffer.
    new Uint8Array(core.memory.buffer, ptr, bytes.length).set(bytes);
    core.open(slot);
    return decodeResponse();
  }
  if (message.kind === "clear") {
    core.clear(checkedSlot(message.slot));
    return {};
  }
  if (message.kind === "page") {
    const slot = checkedSlot(message.slot);
    const { start } = message;
    if (!Number.isSafeInteger(start) || start < 0 || start > 0xffffffff) throw new Error("Invalid page offset.");
    core.page(slot, start);
    return decodeResponse();
  }
  if (message.kind === "compare") {
    core.compare();
    return decodeResponse();
  }
  throw new Error("Unknown reader command.");
}

self.addEventListener("message", async ({ data }) => {
  try {
    const result = await handle(data);
    self.postMessage({ id: data.id, info: result });
  } catch (error) {
    const message = error instanceof Error ? error.message : "The offline reader failed.";
    self.postMessage({ id: data?.id, error: message });
  }
});
