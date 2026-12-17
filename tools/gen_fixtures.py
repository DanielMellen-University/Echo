#!/usr/bin/env python3
"""Independent reference encoder for the Echo v1 fixtures.

Uses only the Python standard library. CRC-32C is computed bitwise here, not
taken from zlib (zlib.crc32 is CRC-32/ISO-HDLC, a different polynomial).
Run from the repository root: python3 tools/gen_fixtures.py
"""
import hashlib
import json
import os
import struct

M = (1 << 64) - 1


# ---------- SplitMix64 ----------
def sm_next(state):
    state = (state + 0x9E3779B97F4A7C15) & M
    z = state
    z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & M
    z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & M
    return state, (z ^ (z >> 31))


def bounded(state, n):
    """Uniform draw in [0, n) by rejection sampling on the lowest bits."""
    k = (n - 1).bit_length()
    mask = (1 << k) - 1
    while True:
        state, w = sm_next(state)
        v = w & mask
        if v < n:
            return state, v


# ---------- CRC-32C (Castagnoli) ----------
def crc32c_final(data):
    crc = 0xFFFFFFFF
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = (crc >> 1) ^ 0x82F63B78 if crc & 1 else crc >> 1
    return crc ^ 0xFFFFFFFF


assert crc32c_final(b"123456789") == 0xE3069283

# ---------- Wire format ----------
MAGIC = b"ECHO"
CHUNK_MAGIC = b"ECHC"
END_MARKER = b"EHCE"
FILE_HEADER_LEN = 36
PRODUCER_JOBQUEUE = 1
SCHEMA_JOBQUEUE = 1
TICK_UNIT_STEP = 1

CHUNK_EVENTS = 1
CHUNK_TERMINAL = 2
CHUNK_HEADER_LEN = 32

REC_INPUT = 1
REC_OBSERVATION = 2
REC_CHECKPOINT = 3
FLAG_OPTIONAL = 1

INPUT_ARRIVAL = 1
OBS_START = 1
OBS_FINISH = 2
STATE_TAG = b"echo.jobqueue.state.v1\x00"


def file_header(seed, producer_id=PRODUCER_JOBQUEUE, schema_id=SCHEMA_JOBQUEUE,
                major=1, minor=0, flags=0, producer_version=1, schema_version=1,
                tick_unit=TICK_UNIT_STEP, header_len=FILE_HEADER_LEN):
    h = struct.pack("<4sHHHHIIHHHHQ", MAGIC, major, minor, header_len, flags,
                    producer_id, producer_version, schema_id, schema_version,
                    tick_unit, 0, seed)
    assert len(h) == FILE_HEADER_LEN, len(h)
    return h


def event(cls, tick, ordinal, payload=b"", flags=0, reserved=0):
    body = struct.pack("<BBHQII", cls, flags, reserved, tick, ordinal, len(payload)) + payload
    return struct.pack("<I", len(body)) + body


def chunk(ctype, seq, first_tick, count, payload, flags=0, crc_override=None):
    hdr = struct.pack("<4sHHIIQII", CHUNK_MAGIC, ctype, flags, seq, len(payload),
                      first_tick, count, 0)
    assert len(hdr) == CHUNK_HEADER_LEN
    crc = crc32c_final(hdr + payload) if crc_override is None else crc_override
    return hdr + payload + struct.pack("<I", crc) + END_MARKER


def terminal_chunk(seq, final_tick, chunk_count, event_count, counts, status=0):
    payload = struct.pack("<QQQQQBBH", chunk_count, event_count, counts[0],
                          counts[1], counts[2], status, 0, 0)
    assert len(payload) == 44
    return chunk(CHUNK_TERMINAL, seq, final_tick, 0, payload)


def parse_event(raw, off):
    ln = struct.unpack_from("<I", raw, off)[0]
    cls, flags, res, tick, ordinal, plen = struct.unpack_from("<BBHQII", raw, off + 4)
    return dict(len=ln, cls=cls, flags=flags, tick=tick, ordinal=ordinal,
                payload=raw[off + 24:off + 24 + plen], size=4 + ln)


def split_events(payload):
    out, off = [], 0
    while off < len(payload):
        e = parse_event(payload, off)
        out.append(e)
        off += e["size"]
    return out


# ---------- Job queue demo ----------
class JobQueue:
    def __init__(self, seed, ticks, jobs, reverse_tie_at=None):
        self.seed = seed
        self.ticks = ticks
        self.rng = seed
        self.arrivals = {}
        self.inputs = []  # (tick, payload) in job id order
        self.jobs = []
        for j in range(jobs):
            self.rng, a = bounded(self.rng, ticks)
            self.rng, s = bounded(self.rng, 5)
            self.rng, p = bounded(self.rng, 3)
            job = dict(id=j, arrival=a, service=s + 1, priority=p)
            self.jobs.append(job)
            self.arrivals.setdefault(a, []).append(job)
            self.inputs.append((a, struct.pack("<BBBBIQ", INPUT_ARRIVAL, p, s + 1, 0, j, a)))
        self.reverse_tie_at = reverse_tie_at

    def canonical(self, clock, queue, running, completed, started):
        b = bytearray(STATE_TAG)
        b += struct.pack("<QQQ", self.seed, self.rng, clock)
        b += struct.pack("<BBBB", 1 if running else 0, running[1] if running else 0,
                         running[2] if running else 0, 0)
        b += struct.pack("<I", running[0] if running else 0)
        b += struct.pack("<III", len(queue), completed, started)
        for j in queue:
            b += struct.pack("<IBBH", j[0], j[1], j[2], 0)
        return bytes(b)

    def run(self):
        queue, running = [], None
        completed = started = 0
        records, observations, checkpoints, ties = [], [], [], []
        for t in range(self.ticks):
            ordinal = 0
            for job in self.arrivals.get(t, []):
                queue.append([job["id"], job["priority"], job["service"]])
            for at, payload in self.inputs:
                if at == t:
                    records.append((REC_INPUT, t, ordinal, payload))
                    ordinal += 1
            if running is None and queue:
                cands = sorted(queue, key=lambda j: (-j[1], j[0]))
                pick = cands[0]
                if len(cands) > 1 and cands[1][1] == cands[0][1]:
                    ties.append(t)
                    if self.reverse_tie_at == t:
                        pick = cands[1]
                queue.remove(pick)
                running = [pick[0], pick[1], pick[2]]
                started += 1
                payload = struct.pack("<BBHI", OBS_START, pick[1], 0, pick[0])
                records.append((REC_OBSERVATION, t, ordinal, payload))
                observations.append((t, payload))
                ordinal += 1
            if running is not None:
                running[2] -= 1
                if running[2] == 0:
                    completed += 1
                    payload = struct.pack("<BBHI", OBS_FINISH, running[1], 0, running[0])
                    records.append((REC_OBSERVATION, t, ordinal, payload))
                    observations.append((t, payload))
                    ordinal += 1
                    running = None
            state = self.canonical(t + 1, queue, running, completed, started)
            digest = hashlib.sha256(state).digest()
            records.append((REC_CHECKPOINT, t, ordinal, digest))
            checkpoints.append((t, state, digest))
        return records, observations, checkpoints, ties


def simulate(seed, ticks, jobs, reverse_tie_at=None):
    jq = JobQueue(seed, ticks, jobs, reverse_tie_at)
    return (jq,) + jq.run()



# ---------- Fixture writing ----------
SEED = 6
TICKS = 12
JOBS = 8
OUT = "fixtures"


def hexdump(data):
    lines = []
    for off in range(0, len(data), 16):
        part = data[off:off + 16]
        hexpart = " ".join(f"{b:02x}" for b in part)
        text = "".join(chr(b) if 32 <= b < 127 else "." for b in part)
        lines.append(f"{off:08x}  {hexpart:<47}  |{text}|")
    return "\n".join(lines) + "\n"


def chunk_table(data):
    """Walk a trace and return chunk descriptors (no validation beyond framing)."""
    rows = []
    off = FILE_HEADER_LEN
    while off + CHUNK_HEADER_LEN <= len(data):
        magic, ctype, flags, seq, plen, first, count, res = struct.unpack_from("<4sHHIIQII", data, off)
        if magic != CHUNK_MAGIC:
            break
        end = off + CHUNK_HEADER_LEN + plen
        if end + 8 > len(data):
            rows.append(dict(offset=off, type=ctype, seq=seq, payload_len=plen, complete=False))
            break
        crc = struct.unpack_from("<I", data, end)[0]
        rows.append(dict(offset=off, type=ctype, seq=seq, payload_len=plen, first_tick=first,
                         event_count=count, crc32c=f"{crc:08x}",
                         crc_ok=crc == crc32c_final(data[off:end]),
                         end_marker_ok=data[end + 4:end + 8] == END_MARKER, complete=True,
                         payload_offset=off + CHUNK_HEADER_LEN))
        off = end + 8
    return rows, off


def write(name, data=None, text=None):
    path = os.path.join(OUT, name)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    if data is not None:
        with open(path, "wb") as fh:
            fh.write(data)
        with open(path + ".hex", "w", newline="\n") as fh:
            fh.write(hexdump(data))
    if text is not None:
        with open(path, "w", newline="\n") as fh:
            fh.write(text)


def write_json(name, obj):
    write(name, text=json.dumps(obj, indent=2) + "\n")


def trace_summary(data):
    rows, end = chunk_table(data)
    events = []
    for r in rows:
        if r.get("complete") and r["type"] == CHUNK_EVENTS:
            p = data[r["payload_offset"]:r["payload_offset"] + r["payload_len"]]
            for e in split_events(p):
                events.append(dict(chunk=r["seq"], cls=e["cls"], flags=e["flags"], tick=e["tick"],
                                   ordinal=e["ordinal"], payload=e["payload"].hex()))
    return rows, events, end


def main():
    os.makedirs(OUT, exist_ok=True)
    manifest = []

    # SplitMix64 vectors
    vec = ["# SplitMix64 raw output words, reference https://prng.di.unimi.it/splitmix.c",
           "# state starts at the seed, advance then mix, no warmup",
           "# seed state_bytes_le           out1             out2             out3"]
    for seed in (0, 1):
        s, outs = seed, []
        for _ in range(3):
            s, w = sm_next(s)
            outs.append(f"{w:016x}")
        vec.append(f"{seed}    {seed.to_bytes(8, 'little').hex(' ')}  " + " ".join(outs))
    write("splitmix64.txt", text="\n".join(vec) + "\n")

    # 1. Minimal closed trace
    minimal = file_header(0, producer_id=0, schema_id=0) + terminal_chunk(0, 0, 0, 0, [0, 0, 0])
    write("minimal-closed.echo", minimal)
    rows, _ = chunk_table(minimal)
    write_json("minimal-closed.json", dict(
        description="File header with producer_id 0 and schema_id 0, seed 0, followed by one terminal chunk and nothing else.",
        size=len(minimal), status="complete", chunks=rows,
        terminal=dict(chunk_count=0, event_count=0, input_count=0, observation_count=0,
                      checkpoint_count=0, final_tick=0, status=0),
        events=[]))
    manifest.append(("minimal-closed.echo", "complete", "no events"))

    # 2. Full seeded trace with an opaque binary payload containing NUL
    jq, records, obs, cps, ties = simulate(SEED, TICKS, JOBS)
    events = [event(c, t, o, p) for (c, t, o, p) in records]
    opaque = b"\x00echo\x00\xff\x10binary\x00payload"
    # place the optional opaque record after the last record of tick 2, ordinal next
    tick2 = [i for i, r in enumerate(records) if r[1] == 2]
    insert_at = tick2[-1] + 1
    next_ord = records[tick2[-1]][2] + 1
    events.insert(insert_at, event(0x40, 2, next_ord, opaque, flags=FLAG_OPTIONAL))
    records_with_opaque = list(records)
    records_with_opaque.insert(insert_at, (0x40, 2, next_ord, opaque))
    groups, cur, cur_tick = [], [], None
    for i, raw in enumerate(events):
        t = parse_event(raw, 0)["tick"]
        if cur and t != cur_tick and len(cur) >= 6:
            groups.append(cur); cur = []
        cur.append(i); cur_tick = t
    groups.append(cur)
    seeded = bytearray(file_header(SEED))
    counts = [0, 0, 0]
    final_tick = 0
    for seq, idxs in enumerate(groups):
        payload = b"".join(events[i] for i in idxs)
        seeded += chunk(CHUNK_EVENTS, seq, parse_event(events[idxs[0]], 0)["tick"], len(idxs), payload)
    for c, t, o, p in records:
        counts[c - 1] += 1
        final_tick = t
    seeded += terminal_chunk(len(groups), final_tick, len(groups), len(events), counts)
    seeded = bytes(seeded)
    write("seeded-jobqueue.echo", seeded)
    rows, decoded, end = trace_summary(seeded)
    write_json("seeded-jobqueue.json", dict(
        description="Seeded job queue run, seed 6, 12 ticks, 8 jobs, plus one optional opaque record (class 0x40) at tick 2 whose payload contains NUL bytes.",
        seed=SEED, ticks=TICKS, jobs=JOBS, size=len(seeded), status="complete",
        job_list=jq.jobs, tie_ticks=ties, chunks=rows,
        terminal=dict(chunk_count=len(groups), event_count=len(events), input_count=counts[0],
                      observation_count=counts[1], checkpoint_count=counts[2],
                      final_tick=final_tick, status=0),
        events=decoded))
    manifest.append(("seeded-jobqueue.echo", "complete", f"{len(events)} events in {len(groups)} event chunks"))

    # 3. Canonical state pairs
    states = []
    for t, state, digest in cps:
        states.append(dict(tick=t, canonical=state.hex(), sha256=digest.hex()))
    base_t, base_state, base_digest = cps[6]
    # find a checkpoint whose queue holds at least two jobs
    swap = None
    for t, state, digest in cps:
        qlen = struct.unpack_from("<I", state, len(STATE_TAG) + 24 + 8)[0]
        if qlen >= 2:
            off = len(STATE_TAG) + 24 + 20
            a = state[off:off + 8]
            b = state[off + 8:off + 16]
            swapped = state[:off] + b + a + state[off + 16:]
            swap = dict(tick=t, queue_len=qlen, original_sha256=digest.hex(),
                        swapped_queue=swapped.hex(), swapped_sha256=hashlib.sha256(swapped).hexdigest())
            break
    write("canonical/state-tick6.bin", base_state)
    write_json("canonical/states.json", dict(
        description="Canonical job queue state after each tick of seeded-jobqueue.echo, with SHA-256 digests. The state has no map; queue order is significant, so swapping the first two queued jobs must change the digest.",
        domain_tag=STATE_TAG.hex(), checkpoints=states, queue_swap=swap))
    manifest.append(("canonical/states.json", "n/a", f"{len(states)} checkpoints"))

    # 4. Truncated tail: cut the second event chunk (sequence 1) in four places
    rows, _ = chunk_table(seeded)
    target = rows[1]
    pstart = target["payload_offset"]
    pend = pstart + target["payload_len"]
    cuts = dict(header=target["offset"] + 10, payload=pstart + target["payload_len"] // 2,
                checksum=pend + 2, end_marker=pend + 6)
    verified_before = rows[0]["offset"] + CHUNK_HEADER_LEN + rows[0]["payload_len"] + 8
    for where, cut in cuts.items():
        data = seeded[:cut]
        write(f"truncated-{where}.echo", data)
        write_json(f"truncated-{where}.json", dict(
            description=f"seeded-jobqueue.echo cut inside the {where.replace('_', ' ')} of event chunk sequence 1.",
            size=len(data), status="incomplete", reason="unverified_tail",
            verified_chunks=1, verified_end_offset=verified_before, first_bad_offset=target["offset"]))
        manifest.append((f"truncated-{where}.echo", "incomplete", "unverified tail at chunk 1"))
    cut_header = seeded[:20]
    write("truncated-file-header.echo", cut_header)
    write_json("truncated-file-header.json", dict(
        description="The first 20 bytes of seeded-jobqueue.echo, inside the 36-byte file header.",
        size=20, status="corrupt", reason="short_file_header", first_bad_offset=0))
    manifest.append(("truncated-file-header.echo", "corrupt", "short file header"))

    # 5. Terminal record removed at a clean chunk boundary
    term = rows[-1]
    no_term = seeded[:term["offset"]]
    write("missing-terminal.echo", no_term)
    write_json("missing-terminal.json", dict(
        description="seeded-jobqueue.echo with the whole terminal chunk removed, ending on a clean chunk boundary.",
        size=len(no_term), status="incomplete", reason="missing_terminal",
        verified_chunks=len(rows) - 1, verified_end_offset=len(no_term), first_bad_offset=len(no_term)))
    manifest.append(("missing-terminal.echo", "incomplete", "terminal record missing"))

    # trailing bytes after the terminal record
    trailing = seeded + b"\x00\x01\x02"
    write("trailing-bytes.echo", trailing)
    write_json("trailing-bytes.json", dict(
        description="seeded-jobqueue.echo followed by three extra bytes.",
        size=len(trailing), status="corrupt", reason="trailing_bytes", first_bad_offset=len(seeded)))
    manifest.append(("trailing-bytes.echo", "corrupt", "bytes after terminal record"))

    # 6. Bad checksum in a complete chunk, and a corrupt middle chunk before a good one
    mid = rows[1]
    bad = bytearray(seeded)
    flip = mid["payload_offset"] + 5
    bad[flip] ^= 0x01
    bad = bytes(bad)
    write("bad-checksum.echo", bad)
    write_json("bad-checksum.json", dict(
        description="seeded-jobqueue.echo with one payload byte of event chunk sequence 1 flipped. The chunk is complete, its stored CRC and end marker are unchanged.",
        size=len(bad), status="corrupt", reason="bad_checksum", flipped_offset=flip,
        verified_chunks=1, first_bad_offset=mid["offset"]))
    manifest.append(("bad-checksum.echo", "corrupt", "bad checksum in chunk 1"))
    bad2 = bytearray(seeded)
    m2 = rows[2]
    bad2[m2["payload_offset"] + 3] ^= 0x80
    bad2 = bytes(bad2)
    write("bad-checksum-middle.echo", bad2)
    write_json("bad-checksum-middle.json", dict(
        description="seeded-jobqueue.echo with one payload byte of event chunk sequence 2 flipped; later chunks, including the terminal record, are intact.",
        size=len(bad2), status="corrupt", reason="bad_checksum", flipped_offset=m2["payload_offset"] + 3,
        verified_chunks=2, first_bad_offset=m2["offset"]))
    manifest.append(("bad-checksum-middle.echo", "corrupt", "bad checksum in a middle chunk"))

    # 7. Version and extension handling
    major2 = file_header(SEED, major=2) + seeded[FILE_HEADER_LEN:]
    write("unsupported-major.echo", major2)
    write_json("unsupported-major.json", dict(
        description="seeded-jobqueue.echo with major version 2 in the file header.",
        size=len(major2), status="corrupt", reason="unsupported_major", first_bad_offset=4))
    manifest.append(("unsupported-major.echo", "corrupt", "major version 2"))

    req = list(events)
    req[insert_at] = event(0x41, 2, next_ord, opaque, flags=0)
    req_trace = rebuild(SEED, req, groups)
    write("unknown-required.echo", req_trace)
    write_json("unknown-required.json", dict(
        description="seeded-jobqueue.echo with the optional opaque record changed to class 0x41 without the optional flag.",
        size=len(req_trace), status="corrupt", reason="unknown_required_record"))
    manifest.append(("unknown-required.echo", "corrupt", "unknown required record"))

    opt = list(events)
    opt_payload = b"\x01\x00future\x00"
    opt.insert(insert_at + 1, event(0x42, 2, next_ord + 1, opt_payload, flags=FLAG_OPTIONAL))
    # ordinals after it in the same tick shift by one
    fixed = []
    shift_tick_ords = {}
    for raw in opt:
        e = parse_event(raw, 0)
        fixed.append(raw)
    opt_trace = rebuild_by_tick_order(SEED, opt)
    write("unknown-optional.echo", opt_trace)
    rows_o, dec_o, _ = trace_summary(opt_trace)
    write_json("unknown-optional.json", dict(
        description="seeded-jobqueue.echo plus a second optional record (class 0x42) at tick 2. Readers skip it but keep it in (tick, ordinal) order.",
        size=len(opt_trace), status="complete", skipped_optional_records=2,
        chunks=rows_o, events=dec_o))
    manifest.append(("unknown-optional.echo", "complete", "unknown optional records skipped"))

    other = file_header(SEED, producer_id=7, schema_id=9) + seeded[FILE_HEADER_LEN:]
    write("other-producer.echo", other)
    write_json("other-producer.json", dict(
        description="seeded-jobqueue.echo with producer_id 7 and schema_id 9, a generic non-Relic producer. Inspection works; replay needs a matching adapter.",
        size=len(other), status="complete", producer_id=7, schema_id=9))
    manifest.append(("other-producer.echo", "complete", "generic producer id"))

    # 8. Bounds and ordering
    big = bytearray(seeded)
    struct.pack_into("<I", big, rows[1]["offset"] + 12, 0xFFFFFFF0)
    big = bytes(big)
    write("oversized-chunk.echo", big)
    write_json("oversized-chunk.json", dict(
        description="seeded-jobqueue.echo with payload_len of event chunk sequence 1 set to 4294967280, above the 16 MiB chunk limit.",
        size=len(big), status="corrupt", reason="chunk_too_large", first_bad_offset=rows[1]["offset"]))
    manifest.append(("oversized-chunk.echo", "corrupt", "chunk length over limit"))

    spill = list(events)
    e0 = parse_event(spill[3], 0)
    raw = bytearray(spill[3])
    struct.pack_into("<I", raw, 0, e0["len"] + 4096)
    spill[3] = bytes(raw)
    spill_trace = rebuild(SEED, spill, groups)
    write("event-spill.echo", spill_trace)
    write_json("event-spill.json", dict(
        description="seeded-jobqueue.echo with the length of the fourth event increased by 4096 so it runs past the end of its chunk. The chunk CRC is recomputed, so the failure is framing, not checksum.",
        status="corrupt", reason="event_spill"))
    manifest.append(("event-spill.echo", "corrupt", "event runs past its chunk"))

    cnt = bytearray(seeded)
    struct.pack_into("<I", cnt, rows[1]["offset"] + 24, rows[1]["event_count"] + 1)
    c = crc32c_final(bytes(cnt[rows[1]["offset"]:rows[1]["payload_offset"] + rows[1]["payload_len"]]))
    struct.pack_into("<I", cnt, rows[1]["payload_offset"] + rows[1]["payload_len"], c)
    cnt = bytes(cnt)
    write("event-count-mismatch.echo", cnt)
    write_json("event-count-mismatch.json", dict(
        description="seeded-jobqueue.echo with event_count of chunk sequence 1 increased by one, CRC recomputed.",
        status="corrupt", reason="event_count_mismatch", first_bad_offset=rows[1]["offset"]))
    manifest.append(("event-count-mismatch.echo", "corrupt", "event count mismatch"))

    back = list(records)
    # swap two consecutive records from different ticks: last record of tick 3 and first of tick 4
    last3 = max(i for i, r in enumerate(back) if r[1] == 3)
    lst = list(back)
    lst[last3], lst[last3 + 1] = lst[last3 + 1], lst[last3]
    back_events = [event(c, t, o, p) for (c, t, o, p) in lst]
    back_trace = rebuild_even(SEED, back_events)
    write("backwards-tick.echo", back_trace)
    write_json("backwards-tick.json", dict(
        description="Clean seeded run with the last record of tick 3 and the first record of tick 4 swapped, so a tick goes backwards.",
        status="corrupt", reason="backwards_tick"))
    manifest.append(("backwards-tick.echo", "corrupt", "tick goes backwards"))

    dup_events = [event(c, t, o, p) for (c, t, o, p) in records]
    # second record of tick 0 repeats ordinal 0 of the first record of tick 0
    c_, t_, o_, p_ = records[1]
    dup_events[1] = event(c_, t_, 0, p_)
    dup_trace = rebuild_even(SEED, dup_events)
    write("duplicate-ordinal.echo", dup_trace)
    write_json("duplicate-ordinal.json", dict(
        description="Clean seeded run where the second record of tick 0 repeats ordinal 0 of the first record of tick 0.",
        status="corrupt", reason="duplicate_ordinal"))
    manifest.append(("duplicate-ordinal.echo", "corrupt", "ordinal repeated within tick 0"))

    # 9. Index rebuild
    index = [dict(seq=r["seq"], offset=r["offset"], first_tick=r["first_tick"],
                  event_count=r["event_count"], type=r["type"]) for r in rows]
    write_json("index/seeded-jobqueue.index.json", dict(
        description="Chunk index rebuilt by scanning seeded-jobqueue.echo. Repeated scans must give the same list.",
        source="seeded-jobqueue.echo", index=index))
    trows, _ = chunk_table(seeded[:cuts["payload"]])
    write_json("index/truncated-payload.index.json", dict(
        description="Chunk index rebuilt from truncated-payload.echo. The unverified tail chunk is not indexed.",
        source="truncated-payload.echo",
        index=[dict(seq=r["seq"], offset=r["offset"], first_tick=r["first_tick"],
                    event_count=r["event_count"], type=r["type"]) for r in trows if r.get("complete")]))
    manifest.append(("index/", "n/a", "rebuilt chunk indexes"))

    # 10 and 11. Replay transcripts
    names = {1: "input", 2: "observation", 3: "checkpoint"}
    def transcript(recs):
        return "\n".join(f"{t} {o} {names[c]} {p.hex()}" for (c, t, o, p) in recs) + "\n"
    clean = list(records)
    write("replay/clean.transcript", text=transcript(clean))
    jq_d, rec_d, obs_d, cps_d, ties_d = simulate(SEED, TICKS, JOBS, reverse_tie_at=6)
    write("replay/diverged.transcript", text=transcript(rec_d))
    first = None
    ba, bb = {}, {}
    for c, t, o, p in clean: ba.setdefault(t, []).append((c, o, p))
    for c, t, o, p in rec_d: bb.setdefault(t, []).append((c, o, p))
    first = next(t for t in sorted(ba) if ba[t] != bb.get(t))
    exp_cp = [p for (c, t, o, p) in clean if c == REC_CHECKPOINT and t == first][0]
    act_cp = [p for (c, t, o, p) in rec_d if c == REC_CHECKPOINT and t == first][0]
    write_json("replay/divergence.json", dict(
        description="Controlled divergence: same seed and inputs, but at tick 6 the scheduler picks the second of two waiting jobs with equal priority.",
        seed=SEED, reverse_tie_at=6, first_mismatch_tick=first,
        expected_checkpoint=exp_cp.hex(), actual_checkpoint=act_cp.hex(),
        expected_records_at_tick=[dict(cls=names[c], ordinal=o, payload=p.hex()) for (c, o, p) in ba[first]],
        actual_records_at_tick=[dict(cls=names[c], ordinal=o, payload=p.hex()) for (c, o, p) in bb[first]],
        final_checkpoint_equal=cps[-1][2] == cps_d[-1][2]))
    manifest.append(("replay/", "n/a", f"clean and diverged transcripts, first mismatch at tick {first}"))

    lines = ["# Fixture list", "", "| File | Expected status | Notes |", "| --- | --- | --- |"]
    for n, s, note in manifest:
        lines.append(f"| {n} | {s} | {note} |")
    write("MANIFEST.md", text="\n".join(lines) + "\n")
    print("first mismatch tick", first)


def rebuild(seed, events, groups):
    out = bytearray(file_header(seed))
    counts = [0, 0, 0]
    final_tick = 0
    total = 0
    for seq, idxs in enumerate(groups):
        payload = b"".join(events[i] for i in idxs)
        out += chunk(CHUNK_EVENTS, seq, parse_event(events[idxs[0]], 0)["tick"], len(idxs), payload)
    for raw in events:
        e = parse_event(raw, 0)
        if 1 <= e["cls"] <= 3:
            counts[e["cls"] - 1] += 1
        total += 1
        final_tick = max(final_tick, e["tick"])
    out += terminal_chunk(len(groups), final_tick, len(groups), total, counts)
    return bytes(out)


def regroup(events):
    groups, cur, cur_tick = [], [], None
    for i, raw in enumerate(events):
        t = parse_event(raw, 0)["tick"]
        if cur and t != cur_tick and len(cur) >= 6:
            groups.append(cur); cur = []
        cur.append(i); cur_tick = t
    groups.append(cur)
    return groups


def rebuild_by_tick_order(seed, events):
    return rebuild(seed, events, regroup(events))


def rebuild_even(seed, events):
    return rebuild(seed, events, regroup(events))


if __name__ == "__main__":
    main()
