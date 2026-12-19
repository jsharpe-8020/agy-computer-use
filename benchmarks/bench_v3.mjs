#!/usr/bin/env node
// Real measured head-to-head v3.0 microbenchmarks for agy-cu.
import { spawn } from "node:child_process";
import { mkdtempSync, writeFileSync, rmSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = dirname(fileURLToPath(import.meta.url));
const repoRoot = join(__dirname, "..");
const bin = join(repoRoot, ".build", "release", "agy-cu");

function runMCPBatch(args, requests, env = {}) {
  return new Promise((resolve, reject) => {
    const proc = spawn(bin, args, { env: { ...process.env, AGY_CU_AUTO_REAP: "0", ...env } });
    const pending = new Map();
    const responses = [];
    let buf = "";

    proc.stdout.on("data", (chunk) => {
      buf += chunk.toString("utf8");
      let nl;
      while ((nl = buf.indexOf("\n")) !== -1) {
        const line = buf.slice(0, nl).trim();
        buf = buf.slice(nl + 1);
        if (!line) continue;
        const msg = JSON.parse(line);
        const sentAt = pending.get(msg.id);
        responses.push({ msg, latencyMs: sentAt ? performance.now() - sentAt : 0 });
        if (responses.length === requests.length) {
          proc.stdin.end();
        }
      }
    });
    proc.stderr.on("data", () => {});
    proc.on("error", reject);
    proc.on("close", (code) => {
      resolve({ code, responses });
    });

    for (const req of requests) {
      pending.set(req.id, performance.now());
      proc.stdin.write(JSON.stringify(req) + "\n");
    }
  });
}

function median(arr) {
  if (!arr.length) return 0;
  const s = [...arr].sort((a, b) => a - b);
  return s[Math.floor(s.length / 2)];
}

async function benchProfileSchemas() {
  const full = await runMCPBatch(["--profile", "full"], [{ jsonrpc: "2.0", id: 1, method: "tools/list" }]);
  const minimal = await runMCPBatch(["--profile", "minimal"], [{ jsonrpc: "2.0", id: 1, method: "tools/list" }]);
  const fullStr = JSON.stringify(full.responses[0].msg.result);
  const minStr = JSON.stringify(minimal.responses[0].msg.result);
  const fullBytes = Buffer.byteLength(fullStr, "utf8");
  const minBytes = Buffer.byteLength(minStr, "utf8");
  const reduction = ((1 - minBytes / fullBytes) * 100).toFixed(1);
  return {
    full_tools: full.responses[0].msg.result.tools.length,
    minimal_tools: minimal.responses[0].msg.result.tools.length,
    full_bytes: fullBytes,
    minimal_bytes: minBytes,
    reduction_pct: Number(reduction),
  };
}

async function benchConcurrentReads() {
  const reqs = Array.from({ length: 8 }, (_, i) => ({
    jsonrpc: "2.0",
    id: i + 1,
    method: "tools/call",
    params: { name: "cu_status", arguments: {} },
  }));
  const t0 = performance.now();
  const res = await runMCPBatch([], reqs);
  const wallMs = performance.now() - t0;
  const okCount = res.responses.filter((r) => !r.msg.result?.isError).length;
  return { calls: reqs.length, ok: okCount, wall_ms: Number(wallMs.toFixed(2)) };
}

async function benchDaemonIPC() {
  const tmp = mkdtempSync(join(tmpdir(), "agy-cu-bench-"));
  const sock = join(tmp, "d.sock");
  const daemon = spawn(bin, ["--daemon", "--socket", sock], { env: { ...process.env, AGY_CU_AUTO_REAP: "0" } });
  await new Promise((r) => setTimeout(r, 250));

  try {
    const reqs = Array.from({ length: 40 }, (_, i) => ({ jsonrpc: "2.0", id: i + 1, method: "ping" }));
    const client = spawn(bin, ["--connect", "--socket", sock]);
    const times = [];
    let buf = "";
    await new Promise((resolve, reject) => {
      let sentAt = 0;
      let idx = 0;
      const sendNext = () => {
        if (idx >= reqs.length) {
          client.stdin.end();
          return;
        }
        sentAt = performance.now();
        client.stdin.write(JSON.stringify(reqs[idx++]) + "\n");
      };
      client.stdout.on("data", (chunk) => {
        buf += chunk.toString("utf8");
        let nl;
        while ((nl = buf.indexOf("\n")) !== -1) {
          const line = buf.slice(0, nl).trim();
          buf = buf.slice(nl + 1);
          if (!line) continue;
          times.push(performance.now() - sentAt);
          sendNext();
        }
      });
      client.on("error", reject);
      client.on("close", resolve);
      sendNext();
    });
    // Drop first warmup ping
    const warm = times.slice(1);
    return {
      pings: warm.length,
      p50_ms: Number(median(warm).toFixed(3)),
      min_ms: Number(Math.min(...warm).toFixed(3)),
    };
  } finally {
    daemon.kill("SIGTERM");
    await new Promise((r) => setTimeout(r, 150));
    rmSync(tmp, { recursive: true, force: true });
  }
}

async function benchOSAModes() {
  const N = 5;
  const reqs = Array.from({ length: N }, (_, i) => ({
    jsonrpc: "2.0",
    id: i + 1,
    method: "tools/call",
    params: { name: "cu_chrome", arguments: { action: "tabs" } },
  }));
  // Run sequentially to get clean per-call timings
  const runSeq = async (mode) => {
    const proc = spawn(bin, [], { env: { ...process.env, AGY_CU_OSA_MODE: mode, AGY_CU_AUTO_REAP: "0" } });
    const latencies = [];
    let buf = "";
    let ok = true;
    await new Promise((resolve) => {
      let sentAt = 0;
      let idx = 0;
      const sendNext = () => {
        if (idx >= reqs.length) {
          proc.stdin.end();
          return;
        }
        sentAt = performance.now();
        proc.stdin.write(JSON.stringify(reqs[idx++]) + "\n");
      };
      proc.stdout.on("data", (chunk) => {
        buf += chunk.toString("utf8");
        let nl;
        while ((nl = buf.indexOf("\n")) !== -1) {
          const line = buf.slice(0, nl).trim();
          buf = buf.slice(nl + 1);
          if (!line) continue;
          const msg = JSON.parse(line);
          if (msg.result?.isError) ok = false;
          latencies.push(performance.now() - sentAt);
          sendNext();
        }
      });
      proc.on("close", resolve);
      sendNext();
    });
    return { ok, cold_ms: Number((latencies[0] ?? 0).toFixed(2)), warm_p50_ms: Number(median(latencies.slice(1)).toFixed(2)) };
  };

  const inproc = await runSeq("inproc");
  const subproc = await runSeq("subprocess");
  return {
    inproc,
    subprocess: subproc,
    warm_speedup_x: inproc.ok && subproc.ok && inproc.warm_p50_ms > 0
      ? Number((subproc.warm_p50_ms / inproc.warm_p50_ms).toFixed(2))
      : null,
  };
}

async function benchJournalFold() {
  const tmp = mkdtempSync(join(tmpdir(), "agy-cu-jbench-"));
  const jp = join(tmp, "999999-bench.jsonl");
  const lines = [];
  for (let i = 1; i <= 200; i++) {
    lines.push(JSON.stringify({ seq: i, parent_seq: i - 1, type: i === 1 ? "session_start" : i <= 50 ? "tab_opened" : "tool_call", pid: 999999, tab_id: i, initial_url: "https://example.com", ephemeral: true, ok: true, timing_ms: 1.5 }));
  }
  writeFileSync(jp, lines.join("\n") + "\n");
  try {
    const t0 = performance.now();
    await new Promise((resolve, reject) => {
      const p = spawn(bin, ["--cli", "replay", jp]);
      p.on("error", reject);
      p.on("close", resolve);
    });
    const elapsed = performance.now() - t0;
    return { events: 200, cli_replay_wall_ms: Number(elapsed.toFixed(2)) };
  } finally {
    rmSync(tmp, { recursive: true, force: true });
  }
}

const out = {
  timestamp: new Date().toISOString(),
  profile_schemas: await benchProfileSchemas(),
  concurrent_reads: await benchConcurrentReads(),
  daemon_ipc: await benchDaemonIPC(),
  journal_fold: await benchJournalFold(),
  chrome_tabs_osa: await benchOSAModes(),
};

console.log(JSON.stringify(out, null, 2));
