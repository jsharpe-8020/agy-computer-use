# Hand-off: agy-computer-use

Updated 2026-12-21. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety engine | `Sources/AgyCUCore/` (`ControlPlane.swift`, `Session.swift`, `ChromeBridge.swift`, `ChromeCDPClient.swift`, `OSAScriptCache.swift`, `DaemonServer.swift`, `SessionJournal.swift`, `StuckDetector.swift`, `RecipeStore.swift`, `OutputGuard.swift`, `Drivers.swift`, `RemoteNode.swift`, `CaptureEngine.swift`, `Policy.swift`, `MCPProtocol.swift`) | `agy-cu` v3.1.0: 5 NOCA-inspired out-of-model controls + 9 best-of-breed v3.0 pillars + Narsil 3 primitives |
| Entrypoint & CLI modes | `Sources/agy-cu/main.swift` | Concurrent stdio dispatch, `--osa-worker`, `--profile full\|minimal`, `--daemon [--node-port <p>]`, `--connect [--autostart]`, `--cli status\|apps\|reap\|replay\|export-fault\|recipes\|approvals\|approve <id>` |
| Native unit test suite | `Sources/agy-cu-tests/main.swift` | 504 deterministic checks across v2.x, v3.0, hardening regressions, and all 5 v3.1.0 NOCA controls |
| v3 benchmark harness | `benchmarks/bench_v3.mjs` | Measures schema bytes, concurrent reads, Unix-socket daemon IPC, journal replay, and warm `--osa-worker` vs subprocess Chrome `tabs` |
| Antigravity plugin & skill | `plugin/plugin.json`, `plugin/skills/computer-use/SKILL.md`, `scripts/install.sh` | Installs v3.1.0 (`16` full / `4` minimal MCP tools) to `~/.gemini/config/plugins/computer-use/` |
| Repros | `debrief/repros/smoke-v24-chrome-lifecycle.py`, `debrief/repros/verify-v25-deepseek-launch.py`, `debrief/repros/5-plancache-menu-statehash.swift` | Live Chrome lifecycle check, public URL verifier, and `PlanCache` menu `stateHash` repro |

## Key SHAs (`main`)

- `e13e258`: v2.5.3 pre-v3.0 baseline.
- `19eeea9`: v3.0.0 full sweep (9 best-of-breed pillars + Narsil 3 primitives).
- `6fe5293`: v3.0.0 adversarial hardening (457/457 tests).
- `v3.1.0`: 5 NOCA-inspired out-of-model controls (`WINDOW_OCCLUDED` + `expected_state_hash`/`expected_dom_hash`, single-use `ExactApprovalStore`, `RetainedAXStore` + 4-state `value_status`, `IdempotencyLedger` + tri-state `dispatch_status`, declarative `cu_chrome` `expect` receipts; 504/504 tests).

## Run and verify

```bash
make test                         # Build release binary and run 504 native unit tests
make install                      # Stage, codesign, install binary + plugin + skill
node benchmarks/bench_v3.mjs      # Schema, IPC, concurrency, journal, and OSA worker bench
make bench-quick                  # Real Calculator/TextEdit checks + 13 held-out faults (idle desktop)
agy-cu --profile minimal          # Core 4 schema mode (-87.1% bytes)
agy-cu --daemon                   # Shared AF_UNIX daemon (0600, same-UID peer check)
agy-cu --cli reap                 # Sweep orphaned ephemeral tabs from crashed journals
agy-cu --cli approvals            # List pending exact-call approvals
agy-cu --cli approve <apr_id>     # Approve a single-use state-bound CONFIRM_REQUIRED call
```

Verification status (2026-12-21 PT, v3.1.0):
- `make test`: `504/504 passed, 0 failed` (exit `0`, zero Swift compiler warnings; only CLT linker search-path warnings).
- `node benchmarks/bench_v3.mjs`:
  - `profile_schemas`: `21,691 B` (16 tools) -> `2,803 B` (4 tools), `-87.1%`.
  - `concurrent_reads`: `8/8 ok` in `65.14 ms`.
  - `daemon_ipc`: `0.033 ms` p50 (`0.028 ms` min, 39 pings).
  - `journal_fold`: 200 events CLI replay in `66.47 ms`.
  - `chrome_tabs_osa`: warm `--osa-worker` `165.43 ms` vs subprocess `252.82 ms` (`1.53x` faster).
- `make install`: installed v3.1.0 to `~/.gemini/config/plugins/computer-use/bin/agy-cu` (verified `--cli status` + `--cli approvals`).

## Known limits

- macOS 14+ only; custom WebGL/canvas UIs and native drag-and-drop require foreground scope (`background: false`).
- `cu_script` cannot forcibly preempt an infinite JS loop mid-bytecode (`maxLeakedWorkers = 4` fails closed).
- `chrome_cdp` requires Chrome launched with `--remote-debugging-port=9222`; otherwise `ChromeCDPClient` negative-caches the unreachable port (2s TTL) and routes through `--osa-worker`.
- Pre-v3.1.0 live MCP host sessions retain their old binary until restarted (do not kill active IDE/terminal host PIDs directly).
- `ResourceLeaseTable.acquireTab` exists and is unit-tested, but not yet wired into `cu_chrome` handlers.

## Decisions in force

- Keep `ChromeBridge.isCDPLoopbackHost` for denylist checks (`validateTargetURL`) and `ChromeBridge.isStrictLoopbackConnectHost` for outbound CDP allowlists (`ChromeCDPClient`).
- Reject symlinks on app-owned leaf directories (`outputsDir`, `RecipeStore.rootDir`/parent, `ExactApprovalStore` leaf dir/file) without rejecting macOS system ancestors (`/tmp`, `/var`).
- Fail closed on `--node-port` when `AGY_CU_NODE_TOKEN` is missing or blank, on `PolicyRule` when `policy.json` fails to parse, and on `ExactApprovalStore` when `approvals.json` is corrupt or drifted.
- Ready Player One / Hal ethos (`~/Work/debrief/hal-voice/VOICE.md`) remains active default for external copy; `You:Me >= 1.5:1`.
