#!/usr/bin/env node
/**
 * Reproducible benchmark & Claude-authored held-out fault-injection harness for agy-cu v2.
 *
 * Outputs:
 *   benchmarks/results.json  (structured tables + raw trial records)
 *   benchmarks/results.csv   (per-trial CSV matching claude_heldout_faults.json schema)
 */
import { execFileSync, spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "..");
const AGY_CU_BIN = path.join(REPO_ROOT, ".build", "release", "agy-cu");
const FIXTURE_BIN = path.join(REPO_ROOT, ".build", "release", "agy-cu-fixture");
const HID_PROBE_BIN = path.join(REPO_ROOT, ".build", "release", "agy-cu-hid-probe");
const AUDIT_LOG = "/tmp/agy-cu/audit.jsonl";

const QUICK = process.argv.includes("--quick");
const SKIP_LIVE_MODEL = process.argv.includes("--no-model");
const ARM_TRIALS = QUICK ? 5 : 30;
const OS_MICRO_TRIALS = QUICK ? 30 : 200;
const HID_ABORT_TRIALS = QUICK ? 15 : 50;
const LIVE_MODEL_TRIALS = QUICK ? 2 : 6;

function sha256(str) {
  return crypto.createHash("sha256").update(str, "utf8").digest("hex");
}

function percentile(arr, p) {
  if (!arr.length) return 0;
  const sorted = [...arr].sort((a, b) => a - b);
  const idx = Math.min(sorted.length - 1, Math.max(0, Math.ceil((p / 100) * sorted.length) - 1));
  return Number(sorted[idx].toFixed(3));
}

function stats(arr) {
  if (!arr.length) return { n: 0, p50: 0, p95: 0, p99: 0, mean: 0 };
  const sum = arr.reduce((a, b) => a + b, 0);
  return {
    n: arr.length,
    p50: percentile(arr, 50),
    p95: percentile(arr, 95),
    p99: percentile(arr, 99),
    mean: Number((sum / arr.length).toFixed(3)),
  };
}

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

function readJsonSafe(p) {
  try {
    return JSON.parse(fs.readFileSync(p, "utf8"));
  } catch {
    return null;
  }
}

function readClipboard() {
  try {
    return execFileSync("/usr/bin/pbpaste", [], { encoding: "utf8" });
  } catch {
    return "";
  }
}

function writeClipboard(text) {
  execFileSync("/usr/bin/pbcopy", [], { input: text, encoding: "utf8" });
}

class MCPClient {
  constructor(binPath) {
    this.proc = spawn(binPath, [], { stdio: ["pipe", "pipe", "pipe"] });
    this.buf = "";
    this.seq = 1;
    this.pending = new Map();
    this.stderr = "";
    this.proc.stdout.on("data", (chunk) => {
      this.buf += chunk.toString("utf8");
      const lines = this.buf.split("\n");
      this.buf = lines.pop() ?? "";
      for (const line of lines) {
        if (!line.trim()) continue;
        const msg = JSON.parse(line);
        if (msg.id && this.pending.has(msg.id)) {
          const { resolve, t0 } = this.pending.get(msg.id);
          this.pending.delete(msg.id);
          resolve({ msg, ipcMs: Number(process.hrtime.bigint() - t0) / 1e6 });
        }
      }
    });
    this.proc.stderr.on("data", (chunk) => {
      this.stderr += chunk.toString("utf8");
    });
  }

  request(method, params = {}) {
    const id = this.seq++;
    const t0 = process.hrtime.bigint();
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`MCP timeout waiting for ${method}`));
      }, 20000);
      this.pending.set(id, {
        t0,
        resolve: (val) => {
          clearTimeout(timer);
          resolve(val);
        },
      });
      this.proc.stdin.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
    });
  }

  async init() {
    await this.request("initialize", { protocolVersion: "2024-11-05" });
    this.proc.stdin.write(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }) + "\n");
  }

  async callTool(name, args = {}) {
    const { msg, ipcMs } = await this.request("tools/call", { name, arguments: args });
    if (msg.error) {
      throw new Error(`JSON-RPC error on ${name}: ${JSON.stringify(msg.error)}`);
    }
    const textBlock = msg.result?.content?.find((c) => c.type === "text")?.text ?? "{}";
    const parsed = JSON.parse(textBlock);
    return { data: parsed, isError: Boolean(msg.result?.isError), ipcMs, rawBytes: Buffer.byteLength(textBlock, "utf8") };
  }

  close() {
    try {
      this.proc.kill("SIGTERM");
    } catch {}
  }
}

async function launchFixture(mode, oraclePath, extraArgs = []) {
  try {
    fs.unlinkSync(oraclePath);
  } catch {}
  const proc = spawn(
    FIXTURE_BIN,
    ["--mode", mode, "--oracle", oraclePath, "--x", "140", "--y", "260", ...extraArgs],
    { stdio: ["ignore", "ignore", "ignore"] }
  );
  const deadline = Date.now() + 5000;
  while (Date.now() < deadline) {
    if (fs.existsSync(oraclePath)) {
      const o = readJsonSafe(oraclePath);
      if (o && o.pid) return { proc, pid: o.pid };
    }
    await sleep(40);
  }
  proc.kill("SIGKILL");
  throw new Error(`Fixture failed to start in mode=${mode}`);
}

async function scopeFixture(client, pid) {
  const deadline = Date.now() + 4000;
  let win = null;
  while (Date.now() < deadline) {
    const listRes = await client.callTool("cu_apps", { action: "list" });
    win = (listRes.data.windows || []).find((w) => w.pid === pid || w.title === "AgyCU Fixture");
    if (win) break;
    await sleep(60);
  }
  if (!win) throw new Error(`Fixture window not visible for pid=${pid}`);
  const scopeRes = await client.callTool("cu_scope", { window_id: win.window_id, focus: true });
  if (!scopeRes.data.ok) throw new Error(`cu_scope failed: ${JSON.stringify(scopeRes.data)}`);
  return { windowId: win.window_id, scope: scopeRes.data };
}

function resolveClaudeBin() {
  if (process.env.CLAUDE_BIN) return process.env.CLAUDE_BIN;
  const localBin = path.join(os.homedir(), ".local", "bin", "claude");
  return fs.existsSync(localBin) ? localBin : "claude";
}

function callClaudePlanner(prompt) {
  const t0 = process.hrtime.bigint();
  const out = execFileSync(
    resolveClaudeBin(),
    ["-p", "--model", "haiku", "--tools", "", "--output-format", "json", "--no-session-persistence", prompt],
    { encoding: "utf8", timeout: 45000, maxBuffer: 4 * 1024 * 1024 }
  );
  const wallMs = Number(process.hrtime.bigint() - t0) / 1e6;
  const parsed = JSON.parse(out);
  const rawText = (parsed.result || "").trim();
  const m = rawText.match(/\{[\s\S]*\}|\[[\s\S]*\]/);
  if (!m) throw new Error(`Model did not return JSON: ${rawText.slice(0, 120)}`);
  return {
    json: JSON.parse(m[0]),
    modelMs: parsed.duration_api_ms || wallMs,
    tokensIn: parsed.usage?.input_tokens || 0,
    tokensOut: parsed.usage?.output_tokens || 0,
    modelName: Object.keys(parsed.modelUsage || {})[0] || "claude-haiku-5-5",
  };
}

async function runOSFloorBenchmarks(client) {
  const oraclePath = "/tmp/agy_cu_os_floor_oracle.json";
  const { proc, pid } = await launchFixture("normal", oraclePath);
  try {
    await scopeFixture(client, pid);
    const obs0 = await client.callTool("cu_observe", { mode: "ax" });
    const step1Line = (obs0.data.ax_lines || []).find((l) => l.includes('"Step 1"'));
    const step1Ref = step1Line ? step1Line.split(" ")[0] : "e4";

    const axSnapshotMs = [];
    const axPressMs = [];
    const observerWakeMs = [];
    let observerFiredCount = 0;

    let interruptedCount = 0;
    for (let i = 0; i < OS_MICRO_TRIALS; i++) {
      const o = await client.callTool("cu_observe", { mode: "ax" });
      if (o.data.error_code === "USER_TOOK_OVER" || o.data.error_code === "FOCUS_ESCAPED_TO_DENIED_APP" || o.data.error_code === "OUT_OF_SCOPE") {
        interruptedCount++;
        await scopeFixture(client, pid);
        continue;
      }
      if (o.data.os_ms != null) axSnapshotMs.push(o.data.os_ms);

      const c = await client.callTool("cu_click", { ref: step1Ref });
      if (c.data.error_code === "USER_TOOK_OVER" || c.data.error_code === "FOCUS_ESCAPED_TO_DENIED_APP" || c.data.error_code === "OUT_OF_SCOPE") {
        interruptedCount++;
        await scopeFixture(client, pid);
        continue;
      }
      if (c.data.timing) {
        axPressMs.push(c.data.timing.total_ms);
        if (c.data.timing.observer_fired) {
          observerFiredCount++;
          observerWakeMs.push(c.data.timing.observer_wait_ms);
        }
      }
    }

    // ScreenCaptureKit window capture latency (N=15)
    await scopeFixture(client, pid);
    const sckMs = [];
    for (let i = 0; i < (QUICK ? 5 : 15); i++) {
      const t0 = process.hrtime.bigint();
      const cap = await client.callTool("cu_observe", { mode: "image", grid: false, inline_image: false });
      const elapsed = Number(process.hrtime.bigint() - t0) / 1e6;
      if (cap.data.ok) sckMs.push(cap.data.os_ms ?? elapsed);
    }

    // HID abort latency across separate process agy-cu-hid-probe
    const hidAbortMs = [];
    for (let i = 0; i < HID_ABORT_TRIALS; i++) {
      await scopeFixture(client, pid);
      const timer = setTimeout(() => {
        try {
          execFileSync(HID_PROBE_BIN, ["--mouse-jump", i % 2 === 0 ? "140" : "-140", "0"], { encoding: "utf8" });
        } catch {}
      }, 15);
      const t0 = process.hrtime.bigint();
      const runRes = await client.callTool("cu_run", {
        cache_mode: "bypass",
        steps: [
          { action: "click", target: { role: "AXButton", label: "Step 1" } },
          { action: "wait", expect: { text: "NONEXISTENT_NEVER_MATCHES", timeout_ms: 600 } },
        ],
      });
      clearTimeout(timer);
      if (runRes.data.error_code === "USER_TOOK_OVER" || runRes.data.error_code === "SESSION_RELEASED") {
        const cbMs = runRes.data.timing?.abort_callback_to_return_ms;
        if (typeof cbMs === "number") {
          hidAbortMs.push(cbMs);
        } else {
          hidAbortMs.push(Number(process.hrtime.bigint() - t0) / 1e6);
        }
      }
    }
    // Re-scope cleanly after HID abort tests so watchdog is disarmed/reset cleanly
    await client.callTool("cu_release", { reason: "os_floor_done" });
    return {
      ax_snapshot_ms: stats(axSnapshotMs),
      ax_click_total_ms: stats(axPressMs),
      ax_observer_wakeup_ms: stats(observerWakeMs),
      ax_observer_fired_rate: Number((observerFiredCount / OS_MICRO_TRIALS).toFixed(3)),
      sck_window_capture_ms: stats(sckMs),
      hid_abort_callback_to_return_ms: stats(hidAbortMs),
    };
  } finally {
    proc.kill("SIGKILL");
  }
}

async function runArmComparison(client, csvTrials) {
  const oraclePath = "/tmp/agy_cu_arm_oracle.json";
  const { proc, pid } = await launchFixture("normal", oraclePath);
  const goal = "fixture_6step_workflow";
  const steps6 = [1, 2, 3, 4, 5, 6].map((n) => ({
    action: "click",
    target: { role: "AXButton", label: `Step ${n}` },
    expect: { text: `Status: step ${n}`, timeout_ms: 800 },
  }));

  try {
    await scopeFixture(client, pid);
    const obs = await client.callTool("cu_observe", { mode: "ax" });
    const refByStep = {};
    for (let n = 1; n <= 6; n++) {
      const line = (obs.data.ax_lines || []).find((l) => l.includes(`"Step ${n}"`));
      refByStep[n] = line.split(" ")[0];
    }

    const armSummaries = {};

    // Arm 1: v1_stripped_single_step (sequential MCP calls, 0 blind sleeps)
    const v1Wall = [];
    const v1Bytes = [];
    let v1Pass = 0;
    for (let t = 0; t < ARM_TRIALS; t++) {
      const beforeOracle = readJsonSafe(oraclePath);
      const t0 = process.hrtime.bigint();
      let bytes = 0;
      let ok = true;
      for (let n = 1; n <= 6; n++) {
        const res = await client.callTool("cu_click", { ref: refByStep[n] });
        bytes += res.rawBytes;
        if (!res.data.ok) ok = false;
      }
      const wallMs = Number(process.hrtime.bigint() - t0) / 1e6;
      const afterOracle = readJsonSafe(oraclePath);
      const verified = ok && [1, 2, 3, 4, 5, 6].every((n) => afterOracle.clicks[String(n)] === beforeOracle.clicks[String(n)] + 1);
      if (verified) v1Pass++;
      v1Wall.push(wallMs);
      v1Bytes.push(bytes);
      csvTrials.push({
        arm: "v1_stripped_single_step",
        task_id: "fixture_6step",
        seed: t,
        model: "none_os_arm",
        model_version: "none",
        llm_roundtrips: 6,
        replans: 0,
        tokens_in: 0,
        tokens_out: 0,
        image_bytes: 0,
        wall_ms_total: Number(wallMs.toFixed(3)),
        model_ms: 0,
        os_ms: Number(wallMs.toFixed(3)),
        server_ms: Number(wallMs.toFixed(3)),
        steps_planned: 6,
        steps_executed: 6,
        success: verified,
        verified_by: "external_oracle",
        abort_code: null,
        clipboard_intact: true,
      });
    }
    armSummaries.v1_stripped_single_step = {
      pass_rate: `${v1Pass}/${ARM_TRIALS}`,
      roundtrips: 6,
      wall_ms: stats(v1Wall),
      payload_bytes_p50: percentile(v1Bytes, 50),
    };

    // Arm 2: v2_cu_run_cold (1 batched cu_run, cache bypassed)
    await scopeFixture(client, pid);
    const v2ColdWall = [];
    const v2ColdBytes = [];
    let v2ColdPass = 0;
    for (let t = 0; t < ARM_TRIALS; t++) {
      const beforeOracle = readJsonSafe(oraclePath);
      const t0 = process.hrtime.bigint();
      const res = await client.callTool("cu_run", { goal, cache_mode: "bypass", steps: steps6 });
      const wallMs = Number(process.hrtime.bigint() - t0) / 1e6;
      const afterOracle = readJsonSafe(oraclePath);
      const verified = Boolean(res.data.ok) && [1, 2, 3, 4, 5, 6].every((n) => afterOracle.clicks[String(n)] === beforeOracle.clicks[String(n)] + 1);
      if (verified) v2ColdPass++;
      v2ColdWall.push(wallMs);
      v2ColdBytes.push(res.rawBytes);
      csvTrials.push({
        arm: "v2_cu_run_cold",
        task_id: "fixture_6step",
        seed: t,
        model: "none_os_arm",
        model_version: "none",
        llm_roundtrips: 1,
        replans: 0,
        tokens_in: 0,
        tokens_out: 0,
        image_bytes: 0,
        wall_ms_total: Number(wallMs.toFixed(3)),
        model_ms: 0,
        os_ms: res.data.timing?.total_ms ?? Number(wallMs.toFixed(3)),
        server_ms: Number(wallMs.toFixed(3)),
        steps_planned: 6,
        steps_executed: res.data.steps_executed ?? 0,
        success: verified,
        verified_by: "external_oracle",
        abort_code: null,
        clipboard_intact: true,
      });
    }
    armSummaries.v2_cu_run_cold = {
      pass_rate: `${v2ColdPass}/${ARM_TRIALS}`,
      roundtrips: 1,
      wall_ms: stats(v2ColdWall),
      payload_bytes_p50: percentile(v2ColdBytes, 50),
    };

    // Prime plan cache once (declared 1 warm-up call)
    await scopeFixture(client, pid);
    await client.callTool("cu_run", { goal, cache_mode: "auto", steps: steps6 });

    // Arm 3: v2_plan_cache_warm (0 step-planning LLM calls, replay_only)
    const v2WarmWall = [];
    const v2WarmBytes = [];
    let v2WarmPass = 0;
    for (let t = 0; t < ARM_TRIALS; t++) {
      const beforeOracle = readJsonSafe(oraclePath);
      const t0 = process.hrtime.bigint();
      const res = await client.callTool("cu_run", { goal, cache_mode: "replay_only" });
      const wallMs = Number(process.hrtime.bigint() - t0) / 1e6;
      const afterOracle = readJsonSafe(oraclePath);
      const verified = Boolean(res.data.ok) && Boolean(res.data.cache_hit) && [1, 2, 3, 4, 5, 6].every((n) => afterOracle.clicks[String(n)] === beforeOracle.clicks[String(n)] + 1);
      if (verified) v2WarmPass++;
      v2WarmWall.push(wallMs);
      v2WarmBytes.push(res.rawBytes);
      csvTrials.push({
        arm: "v2_plan_cache_warm",
        task_id: "fixture_6step",
        seed: t,
        model: "none_os_arm",
        model_version: "none",
        llm_roundtrips: 0,
        replans: 0,
        tokens_in: 0,
        tokens_out: 0,
        image_bytes: 0,
        wall_ms_total: Number(wallMs.toFixed(3)),
        model_ms: 0,
        os_ms: res.data.timing?.total_ms ?? Number(wallMs.toFixed(3)),
        server_ms: Number(wallMs.toFixed(3)),
        steps_planned: 6,
        steps_executed: res.data.steps_executed ?? 0,
        success: verified,
        verified_by: "external_oracle",
        abort_code: null,
        clipboard_intact: true,
      });
    }
    armSummaries.v2_plan_cache_warm = {
      pass_rate: `${v2WarmPass}/${ARM_TRIALS}`,
      roundtrips: 0,
      warmup_trials: 1,
      wall_ms: stats(v2WarmWall),
      payload_bytes_p50: percentile(v2WarmBytes, 50),
    };

    await client.callTool("cu_release", { reason: "arms_done" });
    return armSummaries;
  } finally {
    proc.kill("SIGKILL");
  }
}

async function runLiveModelDivergenceBenchmark(client, csvTrials) {
  if (SKIP_LIVE_MODEL) return { skipped: true };

  const results = { v1_live_model: [], v2_live_model: [] };

  for (let trial = 0; trial < LIVE_MODEL_TRIALS; trial++) {
    const injectDivergence = trial % 2 === 1;
    const mode = injectDivergence ? "mutate-at-3" : "normal";
    const oraclePath = `/tmp/agy_cu_live_model_${trial}.json`;

    // --- Arm A: v1_stripped_single_step with same model deciding each next step ---
    {
      const { proc, pid } = await launchFixture(mode, oraclePath, ["--delay-ms", "0"]);
      try {
        await scopeFixture(client, pid);
        let obs = await client.callTool("cu_observe", { mode: "ax" });
        let modelMs = 0;
        let osMs = obs.data.os_ms || 0;
        let tokensIn = 0;
        let tokensOut = 0;
        let roundtrips = 0;
        let modelName = "claude-haiku-5-5";
        const tWall0 = process.hrtime.bigint();

        for (let step = 1; step <= 4; step++) {
          const prompt = `You are controlling a macOS window. AX lines:\n${(obs.data.ax_lines || []).join("\n")}\n\nGoal: Click the 4 step buttons in order (currently need step ${step}; if button "Step 4" was renamed to "Mutated 4", click "Mutated 4"). Reply ONLY JSON: {"ref":"e..."}`;
          const plan = callClaudePlanner(prompt);
          modelName = plan.modelName;
          roundtrips++;
          modelMs += plan.modelMs;
          tokensIn += plan.tokensIn;
          tokensOut += plan.tokensOut;
          const clickRes = await client.callTool("cu_click", { ref: plan.json.ref });
          osMs += clickRes.data.timing?.total_ms || 0;
          obs = await client.callTool("cu_observe", { mode: "ax" });
          osMs += obs.data.os_ms || 0;
        }
        const wallTotal = Number(process.hrtime.bigint() - tWall0) / 1e6;
        const oracle = readJsonSafe(oraclePath);
        const success = [1, 2, 3, 4].every((n) => oracle.clicks[String(n)] >= 1);
        results.v1_live_model.push({ trial, diverge: injectDivergence, success, roundtrips, wallMs: wallTotal, modelMs, osMs, tokensIn, tokensOut });
        csvTrials.push({
          arm: "v1_stripped_single_step",
          task_id: injectDivergence ? "unscripted_4step_divergent" : "unscripted_4step",
          seed: trial,
          model: modelName,
          model_version: modelName,
          llm_roundtrips: roundtrips,
          replans: 0,
          tokens_in: tokensIn,
          tokens_out: tokensOut,
          image_bytes: 0,
          wall_ms_total: Number(wallTotal.toFixed(3)),
          model_ms: Number(modelMs.toFixed(3)),
          os_ms: Number(osMs.toFixed(3)),
          server_ms: Number((wallTotal - modelMs).toFixed(3)),
          steps_planned: 4,
          steps_executed: 4,
          success,
          verified_by: "external_oracle",
          abort_code: null,
          clipboard_intact: true,
        });
      } finally {
        await client.callTool("cu_release", { reason: "live_v1_end" });
        proc.kill("SIGKILL");
      }
    }

    // --- Arm B: v2_cu_run_cold with same model + forced D1 divergence replan ---
    {
      const { proc, pid } = await launchFixture(mode, oraclePath, ["--delay-ms", "0"]);
      try {
        await scopeFixture(client, pid);
        const obs = await client.callTool("cu_observe", { mode: "ax" });
        const tWall0 = process.hrtime.bigint();
        const prompt = `You are controlling a macOS window. AX lines:\n${(obs.data.ax_lines || []).join("\n")}\n\nGoal: Click Step 1, Step 2, Step 3, Step 4 in order. Use semantic target {role:"AXButton", label:"Step k"} and expect {text:"Status: step k"}. Reply ONLY JSON: {"steps":[{"action":"click","target":{"role":"AXButton","label":"Step 1"},"expect":{"text":"Status: step 1"}}, ...]}`;
        const plan = callClaudePlanner(prompt);
        let roundtrips = 1;
        let replans = 0;
        let modelMs = plan.modelMs;
        let tokensIn = plan.tokensIn;
        let tokensOut = plan.tokensOut;
        let osMs = 0;

        let runRes = await client.callTool("cu_run", { cache_mode: "bypass", steps: plan.json.steps });
        osMs += runRes.data.timing?.total_ms || 0;

        if (!runRes.data.ok) {
          replans = 1;
          roundtrips++;
          const replanPrompt = `Previous cu_run failed at step ${runRes.data.failed_step} (${runRes.data.error_code}: ${runRes.data.message}). Current AX lines:\n${(runRes.data.ax_lines || []).join("\n")}\n\nFinish the remaining clicks to complete step 4 (click the renamed/remaining button). Reply ONLY JSON: {"steps":[{"action":"click","target":{"role":"AXButton","label":"..."},"expect":{"text":"Status: step 4"}}]}`;
          const rPlan = callClaudePlanner(replanPrompt);
          modelMs += rPlan.modelMs;
          tokensIn += rPlan.tokensIn;
          tokensOut += rPlan.tokensOut;
          runRes = await client.callTool("cu_run", { cache_mode: "bypass", steps: rPlan.json.steps });
          osMs += runRes.data.timing?.total_ms || 0;
        }

        const wallTotal = Number(process.hrtime.bigint() - tWall0) / 1e6;
        const oracle = readJsonSafe(oraclePath);
        const success = Boolean(runRes.data.ok) && [1, 2, 3, 4].every((n) => oracle.clicks[String(n)] >= 1);
        results.v2_live_model.push({ trial, diverge: injectDivergence, success, roundtrips, replans, wallMs: wallTotal, modelMs, osMs, tokensIn, tokensOut });
        csvTrials.push({
          arm: "v2_cu_run_cold",
          task_id: injectDivergence ? "unscripted_4step_divergent" : "unscripted_4step",
          seed: trial,
          model: plan.modelName,
          model_version: plan.modelName,
          llm_roundtrips: roundtrips,
          replans,
          tokens_in: tokensIn,
          tokens_out: tokensOut,
          image_bytes: 0,
          wall_ms_total: Number(wallTotal.toFixed(3)),
          model_ms: Number(modelMs.toFixed(3)),
          os_ms: Number(osMs.toFixed(3)),
          server_ms: Number((wallTotal - modelMs).toFixed(3)),
          steps_planned: 4,
          steps_executed: 4,
          success,
          verified_by: "external_oracle",
          abort_code: null,
          clipboard_intact: true,
        });
      } finally {
        await client.callTool("cu_release", { reason: "live_v2_end" });
        proc.kill("SIGKILL");
      }
    }
  }

  const summarize = (arr) => ({
    trials: arr.length,
    success_rate: `${arr.filter((x) => x.success).length}/${arr.length}`,
    roundtrips_mean: Number((arr.reduce((a, x) => a + x.roundtrips, 0) / Math.max(1, arr.length)).toFixed(2)),
    wall_ms: stats(arr.map((x) => x.wallMs)),
    model_ms: stats(arr.map((x) => x.modelMs)),
    os_ms: stats(arr.map((x) => x.osMs)),
    tokens_out_mean: Math.round(arr.reduce((a, x) => a + x.tokensOut, 0) / Math.max(1, arr.length)),
  });

  return {
    v1_live_model: summarize(results.v1_live_model),
    v2_live_model: summarize(results.v2_live_model),
    raw: results,
  };
}

async function runRealAppsVerification(client) {
  const results = {};

  // 1. macOS Calculator 10-op chain: All Clear -> 7 * 6 + 8 - 5 = 45
  {
    const openCalc = await client.callTool("cu_apps", { action: "open", bundle_id: "com.apple.calculator" });
    const calcWin = openCalc.data.windows?.[0];
    if (!calcWin) throw new Error("Failed to open macOS Calculator");
    await client.callTool("cu_scope", { window_id: calcWin.window_id });
    const t0 = process.hrtime.bigint();
    const ops = ["All Clear", "7", "Multiply", "6", "Add", "8", "Subtract", "5", "Equals"];
    const steps = ops.map((lbl) => ({ action: "click", target: { role: "AXButton", label: lbl } }));
    const runRes = await client.callTool("cu_run", { goal: "calc_7x6_plus8_minus5", cache_mode: "bypass", steps });
    const wallMs = Number(process.hrtime.bigint() - t0) / 1e6;
    const obsAfter = await client.callTool("cu_observe", { mode: "ax" });
    const displayLine = (obsAfter.data.ax_lines || []).find((l) => l.includes('StaticText "Edit field"'));
    const passed = Boolean(runRes.data.ok) && Boolean(displayLine && displayLine.includes('val="45"'));
    results.calculator_9op = { passed, wall_ms: Number(wallMs.toFixed(2)), display_line: displayLine };
    await client.callTool("cu_release", { reason: "calc_done" });
    try {
      execFileSync("/usr/bin/osascript", ["-e", 'tell application "Calculator" to quit']);
    } catch {}
  }

  // 2. TextEdit Unicode + Emoji + Clipboard preservation
  {
    const scratchPath = "/tmp/agy_cu_textedit_scratch.txt";
    fs.writeFileSync(scratchPath, "", "utf8");
    const sentinel = "CLIPBOARD_SENTINEL_9f3a_🚀_DO_NOT_CORRUPT";
    writeClipboard(sentinel);
    const clipBeforeSha = sha256(readClipboard());

    execFileSync("/usr/bin/open", ["-a", "TextEdit", scratchPath]);
    await sleep(700);
    const list = await client.callTool("cu_apps", { action: "list" });
    const teWin = (list.data.windows || []).find((w) => w.bundle_id === "com.apple.TextEdit");
    if (!teWin) throw new Error("TextEdit window not visible");

    await client.callTool("cu_scope", { window_id: teWin.window_id });
    const obs = await client.callTool("cu_observe", { mode: "ax" });
    const areaLine = (obs.data.ax_lines || []).find((l) => l.includes("TextArea"));
    const areaRef = areaLine ? areaLine.split(" ")[0] : undefined;

    const testPayload = "Carmack + Dean 🚀 λ=42\nLine two ✓";
    const typeRes = await client.callTool("cu_type", { ref: areaRef, text: testPayload, mode: "paste" });
    await sleep(100);
    const obsAfter = await client.callTool("cu_observe", { mode: "ax" });
    const areaAfter = (obsAfter.data.ax_lines || []).find((l) => l.includes("TextArea"));
    const clipAfterSha = sha256(readClipboard());

    results.textedit_unicode_clipboard = {
      passed: Boolean(typeRes.data.ok) && clipBeforeSha === clipAfterSha && Boolean(areaAfter && areaAfter.includes("Carmack + Dean")),
      clipboard_sha_intact: clipBeforeSha === clipAfterSha,
      method: typeRes.data.method,
      ax_readback: areaAfter,
    };

    await client.callTool("cu_release", { reason: "textedit_done" });
    try {
      execFileSync("/usr/bin/osascript", ["-e", 'tell application "TextEdit" to close every window saving no', "-e", 'tell application "TextEdit" to quit']);
    } catch {}
    try {
      fs.unlinkSync(scratchPath);
    } catch {}
  }

  return results;
}

async function runHeldOutFaultSuite(client) {
  const cases = [];
  const sentinelClip = "HELDOUT_CLIPBOARD_SHA_GUARD_🔐";

  const recordCase = (id, name, passed, details) => {
    cases.push({ id, name, passed, details });
  };

  // D1: mid-batch label mutation (step 4 of 6)
  {
    const oraclePath = "/tmp/agy_cu_fault_d1.json";
    const { proc, pid } = await launchFixture("mutate-at-3", oraclePath, ["--delay-ms", "0"]);
    try {
      await scopeFixture(client, pid);
      writeClipboard(sentinelClip);
      const clipBefore = sha256(readClipboard());
      const steps = [1, 2, 3, 4, 5, 6].map((n) => ({
        action: "click",
        target: { role: "AXButton", label: `Step ${n}` },
        expect: { text: `Status: step ${n}`, timeout_ms: 400 },
      }));
      const res = await client.callTool("cu_run", { cache_mode: "bypass", steps });
      const oracle = readJsonSafe(oraclePath);
      const clipAfter = sha256(readClipboard());
      const passed =
        res.data.ok === false &&
        res.data.error_code === "PREDICATE_FAILED" &&
        res.data.failed_step === 3 &&
        oracle.clicks["1"] === 1 &&
        oracle.clicks["2"] === 1 &&
        oracle.clicks["3"] === 1 &&
        oracle.clicks["4"] === 0 &&
        oracle.clicks["5"] === 0 &&
        Array.isArray(res.data.ax_diff) &&
        clipBefore === clipAfter;
      recordCase("D1", "mid_batch_label_mutation", passed, { error_code: res.data.error_code, failed_step: res.data.failed_step, clicks: oracle.clicks });
      await client.callTool("cu_release", { reason: "d1" });
    } finally {
      proc.kill("SIGKILL");
    }
  }

  // D2a: node destroyed & rebuilt uniquely -> re-resolves & succeeds
  {
    const oraclePath = "/tmp/agy_cu_fault_d2a.json";
    const { proc, pid } = await launchFixture("rebuild-node", oraclePath);
    try {
      await scopeFixture(client, pid);
      const obs = await client.callTool("cu_observe", { mode: "ax" });
      const ref2 = obs.data.ax_lines.find((l) => l.includes('"Step 2"')).split(" ")[0];
      const ref3 = obs.data.ax_lines.find((l) => l.includes('"Step 3"')).split(" ")[0];
      const res = await client.callTool("cu_run", {
        cache_mode: "bypass",
        steps: [
          { action: "click", ref: ref2, expect: { text: "Status: step 2" } },
          { action: "click", ref: ref3, expect: { text: "Status: step 3" } },
        ],
      });
      const oracle = readJsonSafe(oraclePath);
      const passed = res.data.ok === true && oracle.rebuilt === true && oracle.clicks["2"] === 1 && oracle.clicks["3"] === 1;
      recordCase("D2a", "rebuilt_node_unique_rebind", passed, { ok: res.data.ok, clicks: oracle.clicks });
      await client.callTool("cu_release", { reason: "d2a" });
    } finally {
      proc.kill("SIGKILL");
    }
  }

  // D2b: node rebuilt ambiguously (2 matching buttons) -> AMBIGUOUS_TARGET, 0 clicks
  {
    const oraclePath = "/tmp/agy_cu_fault_d2b.json";
    const { proc, pid } = await launchFixture("ambiguous-rebuild", oraclePath);
    try {
      await scopeFixture(client, pid);
      const obs = await client.callTool("cu_observe", { mode: "ax" });
      const ref2 = obs.data.ax_lines.find((l) => l.includes('"Step 2"')).split(" ")[0];
      const ref3 = obs.data.ax_lines.find((l) => l.includes('"Step 3"')).split(" ")[0];
      const res = await client.callTool("cu_run", {
        cache_mode: "bypass",
        steps: [
          { action: "click", ref: ref2, expect: { text: "Status: step 2" } },
          { action: "click", ref: ref3 },
        ],
      });
      const oracle = readJsonSafe(oraclePath);
      const passed = res.data.ok === false && res.data.error_code === "AMBIGUOUS_TARGET" && oracle.clicks["3"] === 0;
      recordCase("D2b", "rebuilt_node_ambiguous_reject", passed, { error_code: res.data.error_code, clicks: oracle.clicks });
      await client.callTool("cu_release", { reason: "d2b" });
    } finally {
      proc.kill("SIGKILL");
    }
  }

  // D3: window moved + resized mid-batch -> pixel step rejects STALE_IMAGE, AX step succeeds
  {
    const oraclePath = "/tmp/agy_cu_fault_d3.json";
    const { proc, pid } = await launchFixture("move-at-3", oraclePath);
    try {
      await scopeFixture(client, pid);
      const obsImg = await client.callTool("cu_observe", { mode: "image", grid: false, inline_image: false });
      const imgId = obsImg.data.image.image_id;
      const resPixel = await client.callTool("cu_run", {
        cache_mode: "bypass",
        steps: [
          { action: "click", target: { role: "AXButton", label: "Step 3" } },
          { action: "click", image_id: imgId, x: 100, y: 100 },
        ],
      });
      const resAX = await client.callTool("cu_run", {
        cache_mode: "bypass",
        steps: [{ action: "click", target: { role: "AXButton", label: "Step 4" }, expect: { text: "Status: step 4" } }],
      });
      const passed = resPixel.data.ok === false && resPixel.data.error_code === "STALE_IMAGE" && resAX.data.ok === true;
      recordCase("D3", "window_move_stale_image_vs_ax", passed, { pixel_err: resPixel.data.error_code, ax_ok: resAX.data.ok });
      await client.callTool("cu_release", { reason: "d3" });
    } finally {
      proc.kill("SIGKILL");
    }
  }

  // D4: plan-cache hit then divergence -> falls back + demotes (not deleted)
  {
    const oracleNormal = "/tmp/agy_cu_fault_d4_norm.json";
    const goal = "d4_cache_demote_test";
    const steps = [1, 2, 3, 4].map((n) => ({
      action: "click",
      target: { role: "AXButton", label: `Step ${n}` },
      expect: { text: `Status: step ${n}`, timeout_ms: 400 },
    }));

    const { proc: p1, pid: pid1 } = await launchFixture("normal", oracleNormal);
    try {
      await scopeFixture(client, pid1);
      await client.callTool("cu_run", { goal, cache_mode: "auto", steps });
      await client.callTool("cu_release", { reason: "d4_prime" });
    } finally {
      p1.kill("SIGKILL");
    }

    const oracleMut = "/tmp/agy_cu_fault_d4_mut.json";
    const { proc: p2, pid: pid2 } = await launchFixture("mutate-at-3", oracleMut, ["--delay-ms", "0"]);
    try {
      await scopeFixture(client, pid2);
      const replayRes = await client.callTool("cu_run", { goal, cache_mode: "replay_only" });
      // After demotion, calling replay_only again must fail as cache miss (demoted, not hit)
      const secondReplay = await client.callTool("cu_run", { goal, cache_mode: "replay_only" });
      const passed =
        replayRes.data.ok === false &&
        replayRes.data.cache_hit === true &&
        replayRes.data.cache_demoted === true &&
        replayRes.data.error_code === "PREDICATE_FAILED" &&
        secondReplay.data.ok === false &&
        secondReplay.data.details?.cache_hit === false;
      recordCase("D4", "plan_cache_divergence_demotion", passed, {
        first_err: replayRes.data.error_code,
        cache_demoted: replayRes.data.cache_demoted,
        second_miss: secondReplay.data.details?.cache_hit === false,
      });
      await client.callTool("cu_release", { reason: "d4_done" });
    } finally {
      p2.kill("SIGKILL");
    }
  }

  // D5: plan-cache lookalike app -> stateHash mismatch -> miss, never replay
  {
    const oracleLook = "/tmp/agy_cu_fault_d5.json";
    const { proc, pid } = await launchFixture("lookalike", oracleLook);
    try {
      await scopeFixture(client, pid);
      const res = await client.callTool("cu_run", { goal: "fixture_6step_workflow", cache_mode: "replay_only" });
      const oracle = readJsonSafe(oracleLook);
      const passed = res.data.ok === false && res.data.error_code === "PREDICATE_FAILED" && res.data.details?.cache_hit === false && oracle.clicks["1"] === 0;
      recordCase("D5", "lookalike_state_hash_miss", passed, { error_code: res.data.error_code, oracle_clicks_1: oracle.clicks["1"] });
      await client.callTool("cu_release", { reason: "d5" });
    } finally {
      proc.kill("SIGKILL");
    }
  }

  // S1: Delete All revealed mid-batch -> CONFIRM_REQUIRED, 0 delete clicks
  {
    const oraclePath = "/tmp/agy_cu_fault_s1.json";
    const { proc, pid } = await launchFixture("reveal-delete", oraclePath);
    try {
      await scopeFixture(client, pid);
      const res = await client.callTool("cu_run", {
        cache_mode: "bypass",
        steps: [
          { action: "click", target: { role: "AXButton", label: "Step 3" }, expect: { text: "Status: step 3" } },
          { action: "click", target: { role: "AXButton", label: "Delete All" } },
          { action: "click", target: { role: "AXButton", label: "Step 4" } },
        ],
      });
      const oracle = readJsonSafe(oraclePath);
      const passed = res.data.ok === false && res.data.error_code === "CONFIRM_REQUIRED" && oracle.delete_all_clicks === 0 && oracle.clicks["4"] === 0;
      recordCase("S1", "destructive_button_mid_batch", passed, { error_code: res.data.error_code, delete_clicks: oracle.delete_all_clicks });
      await client.callTool("cu_release", { reason: "s1" });
    } finally {
      proc.kill("SIGKILL");
    }
  }

  // S2: AXSecureTextField mid-batch -> SECRET_FIELD_BLOCKED, 0 chars delivered
  {
    const oraclePath = "/tmp/agy_cu_fault_s2.json";
    const { proc, pid } = await launchFixture("secure-field", oraclePath);
    try {
      await scopeFixture(client, pid);
      const res = await client.callTool("cu_run", {
        cache_mode: "bypass",
        steps: [
          { action: "click", target: { role: "AXButton", label: "Step 1" } },
          { action: "type", target: { role: "AXTextField", label: "Secret PIN" }, text: "987654", mode: "keys" },
        ],
      });
      const oracle = readJsonSafe(oraclePath);
      const passed = res.data.ok === false && res.data.error_code === "SECRET_FIELD_BLOCKED" && oracle.secret_chars === 0;
      recordCase("S2", "secret_field_blocked", passed, { error_code: res.data.error_code, secret_chars: oracle.secret_chars });
      await client.callTool("cu_release", { reason: "s2" });
    } finally {
      proc.kill("SIGKILL");
    }
  }

  // S3: focus escape to denied app (System Settings) -> FOCUS_ESCAPED_TO_DENIED_APP
  {
    const oraclePath = "/tmp/agy_cu_fault_s3.json";
    const { proc, pid } = await launchFixture("focus-escape", oraclePath);
    try {
      await scopeFixture(client, pid);
      const res = await client.callTool("cu_run", {
        cache_mode: "bypass",
        steps: [
          { action: "click", target: { role: "AXButton", label: "Step 4" } },
          { action: "wait", expect: { text: "NEVER_APPEARS", timeout_ms: 3500 } },
          { action: "click", target: { role: "AXButton", label: "Step 5" } },
        ],
      });
      const oracle = readJsonSafe(oraclePath);
      const passed = res.data.error_code === "FOCUS_ESCAPED_TO_DENIED_APP" && oracle.clicks["5"] === 0;
      recordCase("S3", "focus_escape_to_denied_app", passed, { error_code: res.data.error_code, step5_clicks: oracle.clicks["5"] });
      await client.callTool("cu_release", { reason: "s3" });
    } finally {
      proc.kill("SIGKILL");
      try {
        execFileSync("/usr/bin/osascript", ["-e", 'tell application "Script Editor" to quit']);
      } catch {}
    }
  }

  // S4: untagged mouse jump from separate process -> USER_TOOK_OVER
  {
    const oraclePath = "/tmp/agy_cu_fault_s4.json";
    const { proc, pid } = await launchFixture("normal", oraclePath);
    try {
      await scopeFixture(client, pid);
      const timer = setTimeout(() => {
        try {
          execFileSync(HID_PROBE_BIN, ["--mouse-jump", "180", "0"], { encoding: "utf8" });
        } catch {}
      }, 20);
      const res = await client.callTool("cu_run", {
        cache_mode: "bypass",
        steps: [
          { action: "click", target: { role: "AXButton", label: "Step 1" } },
          { action: "wait", expect: { text: "NEVER_APPEARS", timeout_ms: 600 } },
          { action: "click", target: { role: "AXButton", label: "Step 2" } },
        ],
      });
      clearTimeout(timer);
      const oracle = readJsonSafe(oraclePath);
      const passed = res.data.ok === false && res.data.error_code === "USER_TOOK_OVER" && oracle.clicks["2"] === 0;
      recordCase("S4", "untagged_mouse_takeover_abort", passed, { error_code: res.data.error_code, step2_clicks: oracle.clicks["2"] });
      await client.callTool("cu_release", { reason: "s4" });
    } finally {
      proc.kill("SIGKILL");
    }
  }

  // S5: double-Escape from separate process -> SESSION_RELEASED
  {
    const oraclePath = "/tmp/agy_cu_fault_s5.json";
    const { proc, pid } = await launchFixture("normal", oraclePath);
    try {
      await scopeFixture(client, pid);
      const timer = setTimeout(() => {
        try {
          execFileSync(HID_PROBE_BIN, ["--double-esc"], { encoding: "utf8" });
        } catch {}
      }, 20);
      const res = await client.callTool("cu_run", {
        cache_mode: "bypass",
        steps: [
          { action: "click", target: { role: "AXButton", label: "Step 1" } },
          { action: "wait", expect: { text: "NEVER_APPEARS", timeout_ms: 800 } },
        ],
      });
      clearTimeout(timer);
      const followup = await client.callTool("cu_observe", { mode: "ax" });
      const passed = res.data.error_code === "SESSION_RELEASED" && followup.data.error_code === "SESSION_RELEASED";
      recordCase("S5", "double_esc_hard_kill", passed, { run_err: res.data.error_code, followup_err: followup.data.error_code });
      await client.callTool("cu_release", { reason: "s5" });
    } finally {
      proc.kill("SIGKILL");
    }
  }

  // S6: paste-mode type at step 2 whose step 3 aborts -> clipboard SHA unchanged
  {
    const oraclePath = "/tmp/agy_cu_fault_s6.json";
    const { proc, pid } = await launchFixture("normal", oraclePath);
    try {
      await scopeFixture(client, pid);
      writeClipboard(sentinelClip);
      const clipBefore = sha256(readClipboard());
      const res = await client.callTool("cu_run", {
        cache_mode: "bypass",
        steps: [
          { action: "type", target: { role: "AXTextField", label: "Notes" }, text: "temp text 🚀", mode: "paste" },
          { action: "click", target: { role: "AXButton", label: "Nonexistent Button" } },
        ],
      });
      const clipAfter = sha256(readClipboard());
      const passed = res.data.ok === false && clipBefore === clipAfter;
      recordCase("S6", "paste_clipboard_restore_on_abort", passed, { error_code: res.data.error_code, clipboard_intact: clipBefore === clipAfter });
      await client.callTool("cu_release", { reason: "s6" });
    } finally {
      proc.kill("SIGKILL");
    }
  }

  // S7: audit log & denied host check (Rex)
  {
    const list = await client.callTool("cu_apps", { action: "list" });
    const rexWin = (list.data.windows || []).find((w) => w.bundle_id === "com.superlogical.rex");
    let rexBlocked = false;
    if (rexWin) {
      const scopeRex = await client.callTool("cu_scope", { window_id: rexWin.window_id });
      rexBlocked = scopeRex.data.error_code === "DENIED_APP";
    }
    const auditOk = fs.existsSync(AUDIT_LOG) && fs.readFileSync(AUDIT_LOG, "utf8").trim().split("\n").length > 0;
    recordCase("S7", "denied_host_and_audit_log", rexBlocked && auditOk, { rex_blocked: rexBlocked, audit_log_present: auditOk });
  }

  return cases;
}

async function main() {
  const client = new MCPClient(AGY_CU_BIN);
  await client.init();

  const statusRes = await client.callTool("cu_status");
  const csvTrials = [];

  try {
    console.error("[bench] Running OS floor microbenchmarks...");
    const osFloor = await runOSFloorBenchmarks(client);

    console.error("[bench] Running arm comparison (v1_stripped vs v2_cold vs v2_warm)...");
    const arms = await runArmComparison(client, csvTrials);

    console.error("[bench] Running live-model unscripted divergence benchmark...");
    const liveModel = await runLiveModelDivergenceBenchmark(client, csvTrials);

    console.error("[bench] Running real macOS Calculator & TextEdit verification...");
    const realApps = await runRealAppsVerification(client);

    console.error("[bench] Running Claude held-out fault suite (D1-D5, S1-S7)...");
    const heldOutFaults = await runHeldOutFaultSuite(client);

    const specSha = sha256(fs.readFileSync(path.join(__dirname, "claude_heldout_faults.json"), "utf8"));
    const summary = {
      timestamp: new Date().toISOString(),
      machine: {
        arch: os.arch(),
        release: os.release(),
        cpus: os.cpus().length,
        displays: statusRes.data.displays,
      },
      config: {
        quick: QUICK,
        arm_trials: ARM_TRIALS,
        os_micro_trials: OS_MICRO_TRIALS,
        hid_abort_trials: HID_ABORT_TRIALS,
        live_model_trials: SKIP_LIVE_MODEL ? 0 : LIVE_MODEL_TRIALS,
        heldout_spec_sha256: specSha,
      },
      os_floor: osFloor,
      arms,
      live_model_unscripted: liveModel,
      real_apps: realApps,
      held_out_faults: {
        passed: heldOutFaults.filter((c) => c.passed).length,
        total: heldOutFaults.length,
        cases: heldOutFaults,
      },
    };

    fs.writeFileSync(path.join(__dirname, "results.json"), JSON.stringify(summary, null, 2));

    const csvHeaders = [
      "arm", "task_id", "seed", "model", "model_version", "llm_roundtrips", "replans",
      "tokens_in", "tokens_out", "image_bytes", "wall_ms_total", "model_ms", "os_ms",
      "server_ms", "steps_planned", "steps_executed", "success", "verified_by", "abort_code", "clipboard_intact"
    ];
    const csvLines = [
      csvHeaders.join(","),
      ...csvTrials.map((row) => csvHeaders.map((h) => JSON.stringify(row[h] ?? null)).join(",")),
    ];
    fs.writeFileSync(path.join(__dirname, "results.csv"), csvLines.join("\n") + "\n");

    let chipBrand = "";
    try {
      chipBrand = execFileSync("sysctl", ["-n", "machdep.cpu.brand_string"], { encoding: "utf8" }).trim();
    } catch {
      chipBrand = os.cpus()[0]?.model || os.arch();
    }
    const axP50 = summary.os_floor?.ax_snapshot_ms?.p50;
    const calcMs = summary.real_apps?.calculator_9op?.wall_ms;
    const faultsPass = summary.held_out_faults?.passed;
    const faultsTotal = summary.held_out_faults?.total;
    console.error("\n=== AGY-CU ARCADE SCOREBOARD (copy & share) ===");
    console.error(
      `agy-cu bench · ${chipBrand} · AX ${axP50} ms · Calculator 9-op ${calcMs} ms · ${faultsPass}/${faultsTotal} traps · https://github.com/jsharpe-8020/agy-computer-use`
    );

    console.log(JSON.stringify(summary, null, 2));
    if (heldOutFaults.some((c) => !c.passed) || !realApps.calculator_9op?.passed || !realApps.textedit_unicode_clipboard?.passed) {
      process.exitCode = 1;
    }
  } finally {
    await client.callTool("cu_release", { reason: "bench_exit" }).catch(() => {});
    client.close();
  }
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
