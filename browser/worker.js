"use strict";
self.addEventListener("message", async (event) => {
  if (event.data.kind !== "init") return;
  try {
    const { instance } = await WebAssembly.instantiate(event.data.module, {});
    self.postMessage({ id: event.data.id, info: {
      maxFileBytes: instance.exports.maxFileBytes(),
      pageSize: instance.exports.pageSize(),
    } });
  } catch {
    self.postMessage({ id: event.data.id, error: "Could not start this browser’s WebAssembly reader." });
  }
});
