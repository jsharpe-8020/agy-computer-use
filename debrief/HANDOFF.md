# Hand-off: agy-computer-use

Updated 2026-12-19. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety engine | `Sources/AgyCUCore/` (`Session.swift`, `ChromeBridge.swift`, `ChromeCDPClient.swift`, `OSAScriptCache.swift`, `DaemonServer.swift`, `SessionJournal.swift`, `StuckDetector.swift`, `RecipeStore.swift`, `OutputGuard.swift`, `Drivers.swift`, `RemoteNode.swift`, `CaptureEngine.swift`, `Policy.swift`, `MCPProtocol.swift`) | `agy-cu` v3.0.0: 9 best-of-breed pillars + Narsil 3 primitives + hardened CDP, `PolicyRule`, `StuckDetector`, `RecipeStore`, leases, and `--osa-worker` |
| Entrypoint & CLI modes | `Sources/agy-cu/main.swift` | Concurrent stdio dispatch (`InFlightTaskRegistry`), `--osa-worker`, `--profile full\|minimal`, `--daemon [--node-port <p>]`, `--connect [--autostart]`, `--cli status\|apps\|reap\|replay\|export-fault\|recipes` |
| Native unit test suite | `Sources/agy-cu-tests/main.swift` | 457 deterministic checks across v2.x, v3.0 pillars, and all 12 adversarial hardening regressions |
| v3.0 benchmark harness | `benchmarks/bench_v3.mjs` | Measures schema bytes, concurrent reads, Unix-socket daemon IPC, journal replay, and warm `--osa-worker` vs subprocess Chrome `tabs` |
| Antigravity plugin & skill | `plugin/plugin.json`, `plugin/skills/computer-use/SKILL.md`, `scripts/install.sh` | Installs v3.0.0 (`16` full / `4` minimal MCP tools) to `~/.gemini/config/plugins/computer-use/` |
| Repros | `debrief/repros/smoke-v24-chrome-lifecycle.py`, `debrief/repros/verify-v25-deepseek-launch.py`, `debrief/repros/5-plancache-menu-statehash.swift` | Live Chrome lifecycle check, public URL verifier, and `PlanCache` menu `stateHash` repro |
| Backup zip archive | `/Users/johnsharpe/Backups/agy-computer-use/agy-computer-use-20261219-1143-efdc4e9.zip` | Offline archive (`1636 KB`, `61 files` at `efdc4e9`, `--no-drive`) |

## Key SHAs (`main`)

- `e13e258`: v2.5.3 pre-v3.0 baseline.
- `19eeea9`: v3.0.0 full sweep (all 9 best-of-breed pillars + Narsil 3 primitives).
- `6fe5293`: v3.0.0 adversarial hardening (all 12 runtime-reproduced findings + 8 static/race/lifecycle defects; 457/457 tests, 0 Swift compiler warnings).

## Run and verify

```bash
make test                         # Build release binary and run 457 native unit tests
make install                      # Stage, codesign, install binary + plugin + skill
node benchmarks/bench_v3.mjs      # Schema, IPC, concurrency, journal, and OSA worker bench
make bench-quick                  # Real Calculator/TextEdit checks + 13 held-out faults (idle desktop)
agy-cu --profile minimal          # Core 4 schema mode (-87.0% bytes)
agy-cu --daemon                   # Shared AF_UNIX daemon (0600, same-UID peer check)
agy-cu --cli reap                 # Sweep orphaned ephemeral tabs from crashed journals
agy-cu --cli recipes              # List persisted parameterized recipes
```

Verification status (2026-12-19 PT, code SHA `6fe5293`):
- `make test`: `457/457 passed, 0 failed` (exit `0`, zero Swift compiler warnings; only CLT linker search-path warnings).
- `--osa-worker` `timeout_sec: 1e30` regression check: `{"exit_code":0,"ok":true,"stderr":"","stdout":"42"}` (exit `0`).
- `node benchmarks/bench_v3.mjs`:
  - `profile_schemas`: `18,246 B` (16 tools) -> `2,363 B` (4 tools), `-87.0%`.
  - `concurrent_reads`: `8/8 ok` in `64.98 ms`.
  - `daemon_ipc`: `0.023 ms` p50 (`0.016 ms` min, 39 pings).
  - `journal_fold`: 200 events CLI replay in `51.45 ms`.
  - `chrome_tabs_osa`: warm `--osa-worker` `166.29 ms` vs subprocess `263.17 ms` (`1.58x` faster).
- `make install`: installed v3.0.0 to `~/.gemini/config/plugins/computer-use/bin/agy-cu`; `--cli status` returned `ok: true`, `version: "3.0.0"`, `tier: "ax+vision+capture"`, `drivers: [chrome_apple_events, chrome_cdp, native_ax]`.
- `debrief/repros/smoke-v24-chrome-lifecycle.py`: Flow A PASS (`0.689s`); Flow B `close_window` hit `reason: "user_viewing"` because Chrome placed `new_window` at `window_index: 1` (scratch window closed cleanly afterward with `allow_unowned: true, force: true`).
- Step 5b: `no local context-index on macOS`.

## Known limits

- macOS 14+ only; custom WebGL/canvas UIs and native drag-and-drop require foreground scope (`background: false`).
- `cu_script` cannot forcibly preempt an infinite JS loop mid-bytecode (`maxLeakedWorkers = 4` fails closed).
- `chrome_cdp` requires Chrome launched with `--remote-debugging-port=9222`; otherwise `ChromeCDPClient` negative-caches the unreachable port (2s TTL) and routes through `--osa-worker`.
- Pre-`6fe5293` live MCP host sessions retain their old binary until restarted (do not kill active IDE/terminal host PIDs directly).
- `ResourceLeaseTable.acquireTab` exists and is unit-tested, but not yet wired into `cu_chrome` handlers.

## Decisions in force

- Keep `ChromeBridge.isCDPLoopbackHost` for denylist checks (`validateTargetURL`) and `ChromeBridge.isStrictLoopbackConnectHost` for outbound CDP allowlists (`ChromeCDPClient`).
- Reject symlinks on app-owned leaf directories (`outputsDir`, `RecipeStore.rootDir`/parent) without rejecting macOS system ancestors (`/tmp`, `/var`).
- Fail closed on `--node-port` when `AGY_CU_NODE_TOKEN` is missing or blank, and on `PolicyRule` when `policy.json` fails to parse.
- Ready Player One / Hal ethos (`~/Work/debrief/hal-voice/VOICE.md`) remains active default for external copy; `You:Me >= 1.5:1`.
