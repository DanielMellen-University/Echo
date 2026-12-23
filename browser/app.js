"use strict";

(() => {
  const element = (id) => document.getElementById(id);
  const boot = element("boot");
  const messages = Object.freeze({
    file_too_large: "This file is larger than the viewer’s 8 MiB input limit.",
    decoded_too_large: "This trace exceeds the viewer’s 16 MiB decoded limit.",
    memory_limit: "Not enough memory within the viewer’s fixed budget.",
    cannot_decode: "The reader could not decode this file.",
    response_limit: "The reader exceeded its output limit.",
    no_file: "No trace selected.",
  });

  function createWorker() {
    const url = URL.createObjectURL(new Blob([element("echo-worker").textContent], { type: "text/javascript" }));
    let worker;
    try {
      worker = new Worker(url);
    } catch (error) {
      URL.revokeObjectURL(url);
      throw error;
    }
    let nextId = 0;
    const pending = new Map();
    worker.addEventListener("message", ({ data }) => {
      const request = pending.get(data.id);
      if (!request) return;
      pending.delete(data.id);
      if (data.error) request.reject(new Error(data.error));
      else request.resolve(data.info);
    });
    worker.addEventListener("error", () => {
      const error = new Error("The offline reader stopped. Reload this page to restart it.");
      boot.textContent = error.message;
      for (const request of pending.values()) request.reject(error);
      pending.clear();
      worker.terminate();
      worker = null;
    });
    function send(kind, fields = {}, transfers = []) {
      if (!worker) return Promise.reject(new Error("The offline reader is unavailable."));
      return new Promise((resolve, reject) => {
        const id = ++nextId;
        pending.set(id, { resolve, reject });
        try {
          worker.postMessage({ id, kind, ...fields }, transfers);
        } catch (error) {
          pending.delete(id);
          reject(error);
        }
      });
    }
    const bytes = Uint8Array.from(atob(element("echo-wasm").textContent.trim()), (ch) => ch.charCodeAt(0));
    const init = send("init", { module: bytes.buffer }, [bytes.buffer]).finally(() => URL.revokeObjectURL(url));
    return { init, send };
  }

  function appendFact(list, label, value) {
    const term = document.createElement("dt");
    const definition = document.createElement("dd");
    term.textContent = label;
    definition.textContent = String(value);
    list.append(term, definition);
  }

  function makePanel(name, slot, reader, maxBytes) {
    const input = element(name + "-file");
    const clear = element(name + "-clear");
    const status = element(name + "-status");
    const filename = element(name + "-name");
    const facts = element(name + "-summary");
    let serial = 0;

    function setSummary(data) {
      const labels = {
        complete: "Complete trace",
        incomplete: "Incomplete trace: showing only verified chunks",
        corrupt: "Corrupt trace: showing only verified chunks",
      };
      status.textContent = labels[data.status] || "Unknown trace status";
      status.dataset.state = data.status;
      if (data.reason !== "none") {
        appendFact(facts, "Reader reason", data.reason.replaceAll("_", " "));
        if (data.first_bad_offset !== null) appendFact(facts, "First bad offset", data.first_bad_offset);
      }
      appendFact(facts, "Verified end offset", data.verified_end_offset);
      if (data.major !== 0) appendFact(facts, "Format", data.major + "." + data.minor + " / " + data.compression);
      if (data.schema !== null) appendFact(facts, "Producer / schema", data.producer + " / " + data.schema + "." + data.schema_version);
      appendFact(facts, "Chunks", data.chunks);
      appendFact(facts, "Events", data.events);
      appendFact(facts, "Checkpoints", data.checkpoints);
      if (data.digest_status !== "none") appendFact(facts, "File digest", "SHA-256 " + data.digest_status + (data.digest ? " " + data.digest : ""));
    }

    async function select(file) {
      const active = ++serial;
      facts.replaceChildren();
      filename.textContent = file ? file.name : "";
      clear.disabled = !file;
      status.dataset.state = "";
      status.textContent = file ? "Reading local trace…" : "No trace selected.";
      try {
        await reader.send("clear", { slot });
        if (!file || active !== serial) return;
        if (file.size > maxBytes) {
          status.textContent = messages.file_too_large;
          status.dataset.state = "corrupt";
          return;
        }
        const bytes = await file.arrayBuffer();
        if (active !== serial) return;
        const data = await reader.send("load", { slot, bytes }, [bytes]);
        if (active !== serial) return;
        if (data.error_code) throw new Error(messages[data.error_code] || "The reader rejected this file.");
        setSummary(data);
      } catch (error) {
        if (active !== serial) return;
        status.textContent = error.message || "Could not read this file.";
        status.dataset.state = "corrupt";
      }
    }

    input.disabled = false;
    input.addEventListener("change", () => void select(input.files[0]));
    clear.addEventListener("click", () => {
      input.value = "";
      void select(null);
    });
  }

  async function start() {
    try {
      const reader = createWorker();
      const limits = await reader.init;
      boot.textContent = "Reader ready. Choose a trace to inspect.";
      makePanel("left", 0, reader, limits.maxFileBytes);
      makePanel("right", 1, reader, limits.maxFileBytes);
    } catch (error) {
      boot.textContent = error.message || "Could not start the offline reader.";
    }
  }

  void start();
})();
