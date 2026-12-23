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
      for (const control of document.querySelectorAll("main input, main button")) control.disabled = true;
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

  function makePanel(name, slot, reader, limits, onChange = () => {}) {
    const input = element(name + "-file");
    const clear = element(name + "-clear");
    const status = element(name + "-status");
    const filename = element(name + "-name");
    const facts = element(name + "-summary");
    const rows = element(name + "-events");
    const previous = element(name + "-prev");
    const next = element(name + "-next");
    const range = element(name + "-range");
    const pageSize = limits.pageSize;
    let serial = 0;
    let pageSerial = 0;
    let summary = null;
    let pageStart = 0;
    let highlight = null;

    function markRows() {
      for (const row of rows.children) {
        row.classList.toggle("mismatch", highlight !== null && row.dataset.tick === highlight);
      }
    }

    function renderEvents(events) {
      const fragment = document.createDocumentFragment();
      let previousTick = null;
      for (const event of events) {
        const row = document.createElement("tr");
        row.dataset.tick = event.tick;
        if (event.tick !== previousTick) row.classList.add("tick-start");
        previousTick = event.tick;
        if (event.class === "checkpoint") row.classList.add("checkpoint");
        const values = [
          event.tick,
          event.ordinal,
          event.class + (event.optional ? " (optional)" : ""),
          event.preview || "(empty)",
        ];
        for (let i = 0; i < values.length; i++) {
          const cell = document.createElement("td");
          cell.textContent = String(values[i]);
          if (i === 3) {
            cell.className = "hex";
            if (event.payload_bytes * 2 > event.preview.length) {
              const cut = document.createElement("small");
              cut.textContent = " … " + event.payload_bytes + " bytes";
              cell.append(cut);
            }
          }
          row.append(cell);
        }
        row.title = "Chunk " + event.chunk + ", offset " + event.offset;
        fragment.append(row);
      }
      rows.replaceChildren(fragment);
      const viewport = rows.closest(".event-scroll");
      viewport.scrollTop = 0;
      markRows();
    }

    async function show(index) {
      const active = serial;
      const page = ++pageSerial;
      if (!summary || !summary.events) return;
      const start = Math.floor(Math.max(0, Math.min(index, summary.events - 1)) / pageSize) * pageSize;
      previous.disabled = true;
      next.disabled = true;
      range.textContent = "Reading event page…";
      try {
        const result = await reader.send("page", { slot, start });
        if (active !== serial || page !== pageSerial) return;
        if (!Array.isArray(result)) throw new Error(messages[result.error_code] || "Could not decode this event page.");
        renderEvents(result);
        pageStart = start;
        range.textContent = (start + 1) + "–" + (start + result.length) + " of " + summary.events;
      } catch (error) {
        if (active !== serial || page !== pageSerial) return;
        range.textContent = error.message;
      } finally {
        if (active === serial && page === pageSerial) {
          previous.disabled = pageStart === 0;
          next.disabled = pageStart + pageSize >= summary.events;
        }
      }
    }

    function setSummary(data) {
      const labels = {
        complete: "Complete trace",
        incomplete: "Incomplete trace: showing only verified chunks",
        corrupt: "Corrupt trace: showing only verified chunks",
      };
      status.textContent = labels[data.status] || "Unknown trace status";
      status.dataset.state = data.status;
      if (data.reason !== "none") {
        const reasons = {
          bad_magic: "The file is not an Echo trace.",
          short_file_header: "The file header is too short or its length is invalid.",
          unverified_tail: "The final bytes cannot be verified.",
          missing_terminal: "The trace ends without a terminal record.",
          bad_checksum: "A chunk checksum failed.",
          digest_mismatch: "The format 2.0 whole-file digest does not match.",
          bad_compression: "The format 2.0 compressed body cannot be decoded.",
          trailing_bytes: "There are extra bytes after the trace ends.",
        };
        appendFact(facts, "Reader reason", reasons[data.reason] || data.reason.replaceAll("_", " "));
        if (data.first_bad_offset !== null) appendFact(facts, "First bad offset", data.first_bad_offset);
      }
      appendFact(facts, "Verified end offset", data.verified_end_offset);
      if (data.major !== 0) appendFact(facts, "Format", data.major + "." + data.minor + " / " + data.compression);
      if (data.schema !== null) appendFact(facts, "Producer / schema", data.producer + " / " + data.schema + "." + data.schema_version);
      appendFact(facts, "Chunks", data.chunks);
      appendFact(facts, "Events", data.events);
      appendFact(facts, "Checkpoints", data.checkpoints);
      appendFact(facts, "File digest", data.digest_status === "none" ? "Not present" :
        "SHA-256 " + data.digest_status + (data.digest ? " " + data.digest : ""));
      appendFact(facts, "Event offsets", data.compression === "deflate" ?
        "Decompressed trace coordinates" : "File byte coordinates");
    }

    async function select(file) {
      const active = ++serial;
      facts.replaceChildren();
      rows.replaceChildren();
      summary = null;
      pageStart = 0;
      highlight = null;
      previous.disabled = true;
      next.disabled = true;
      range.textContent = "No events";
      onChange();
      filename.textContent = file ? file.name : "";
      clear.disabled = !file;
      status.dataset.state = "";
      status.textContent = file ? "Reading local trace…" : "No trace selected.";
      try {
        await reader.send("clear", { slot });
        if (!file || active !== serial) return;
        if (file.size > limits.maxFileBytes) {
          status.textContent = messages.file_too_large;
          status.dataset.state = "corrupt";
          return;
        }
        const bytes = await file.arrayBuffer();
        if (active !== serial) return;
        const data = await reader.send("load", { slot, bytes }, [bytes]);
        if (active !== serial) return;
        if (data.error_code) throw new Error(messages[data.error_code] || "The reader rejected this file.");
        summary = data;
        setSummary(data);
        onChange();
        await show(0);
      } catch (error) {
        if (active !== serial) return;
        status.textContent = error.message || "Could not read this file.";
        status.dataset.state = "corrupt";
      }
    }

    input.disabled = false;
    previous.addEventListener("click", () => void show(pageStart - pageSize));
    next.addEventListener("click", () => void show(pageStart + pageSize));
    input.addEventListener("change", () => void select(input.files[0]));
    clear.addEventListener("click", () => {
      input.value = "";
      void select(null);
    });
    return {
      isComplete: () => summary?.status === "complete",
      hasTrace: () => summary !== null,
      async jump(index) {
        await show(index);
        const row = rows.querySelector("tr.mismatch");
        if (!row) return;
        const viewport = rows.closest(".event-scroll");
        const local = row.getBoundingClientRect().top - viewport.getBoundingClientRect().top + viewport.scrollTop;
        viewport.scrollTop = Math.max(0, local - viewport.clientHeight / 3);
      },
      highlight(tick) {
        highlight = tick;
        markRows();
      },
    };
  }

  function bindComparison(reader, limits) {
    const button = element("compare");
    const jump = element("jump");
    const status = element("comparison-status");
    let generation = 0;
    let result = null;
    const left = makePanel("left", 0, reader, limits, clearResult);
    const right = makePanel("right", 1, reader, limits, clearResult);

    function clearResult() {
      ++generation;
      result = null;
      left.highlight(null);
      right.highlight(null);
      jump.hidden = true;
      const ready = left.isComplete() && right.isComplete();
      button.disabled = !ready;
      status.dataset.state = "";
      status.textContent = ready ? "Both traces are ready to compare." :
        left.hasTrace() && right.hasTrace() ? "Only complete traces can be compared." : "Load two complete traces to compare.";
    }

    async function jumpToResult() {
      if (!result) return;
      await Promise.all([left.jump(result.left_index), right.jump(result.right_index)]);
    }

    button.addEventListener("click", async () => {
      const active = ++generation;
      result = null;
      left.highlight(null);
      right.highlight(null);
      button.disabled = true;
      jump.hidden = true;
      status.dataset.state = "";
      status.textContent = "Comparing verified events…";
      try {
        const found = await reader.send("compare");
        if (active !== generation) return;
        if (found.error_code) throw new Error(messages[found.error_code] || "Comparison failed.");
        if (found.status === "mismatch") {
          result = found;
          status.dataset.state = "mismatch";
          status.textContent = "First mismatch at tick " + found.tick;
          left.highlight(found.tick);
          right.highlight(found.tick);
          jump.hidden = false;
          await jumpToResult();
        } else {
          result = null;
          left.highlight(null);
          right.highlight(null);
          status.dataset.state = found.status === "match" ? "complete" : "corrupt";
          status.textContent = {
            match: "The traces match.",
            schema_mismatch: "These traces use different schemas and cannot be compared.",
            invalid_relic: "A Relic trace has invalid required records and cannot be compared.",
            incomplete_or_corrupt: "Only complete traces can be compared.",
          }[found.status] || "Comparison unavailable.";
        }
      } catch (error) {
        if (active === generation) status.textContent = error.message || "Comparison failed.";
      } finally {
        if (active === generation) button.disabled = !(left.isComplete() && right.isComplete());
      }
    });
    jump.addEventListener("click", () => void jumpToResult());
  }

  async function start() {
    try {
      const reader = createWorker();
      const limits = await reader.init;
      boot.textContent = "Reader ready. Choose a trace to inspect.";
      bindComparison(reader, limits);
    } catch (error) {
      boot.textContent = error.message || "Could not start the offline reader.";
    }
  }

  void start();
})();
