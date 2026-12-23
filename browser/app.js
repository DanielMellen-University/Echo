"use strict";
(() => {
  const boot = document.getElementById("boot");
  const decode = (text) => Uint8Array.from(atob(text.trim()), (ch) => ch.charCodeAt(0));
  const url = URL.createObjectURL(new Blob([document.getElementById("echo-worker").textContent], { type: "text/javascript" }));
  try {
    const worker = new Worker(url);
    worker.addEventListener("message", ({ data }) => {
      URL.revokeObjectURL(url);
      boot.textContent = data.error || "Offline trace reader is ready.";
    }, { once: true });
    worker.addEventListener("error", () => {
      URL.revokeObjectURL(url);
      boot.textContent = "Could not start the offline trace reader.";
    }, { once: true });
    const bytes = decode(document.getElementById("echo-wasm").textContent);
    worker.postMessage({ id: 0, kind: "init", module: bytes.buffer }, [bytes.buffer]);
  } catch {
    URL.revokeObjectURL(url);
    boot.textContent = "Could not start the offline trace reader.";
  }
})();
