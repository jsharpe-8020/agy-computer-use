# Hand-off: agy-computer-use

Updated 2026-12-21. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety engine | `Sources/AgyCUCore/` (`ControlPlane.swift`, `Session.swift`, `ChromeBridge.swift`, `ChromeCDPClient.swift`, `OSAScriptCache.swift`, `DaemonServer.swift`, `SessionJournal.swift`, `StuckDetector.swift`, `RecipeStore.swift`, `OutputGuard.swift`, `Drivers.swift`, `RemoteNode.swift`, `CaptureEngine.swift`, `Policy.swift`, `MCPProtocol.swift`) | `agy-cu` v3.1.0: 5 NOCA-inspired out-of-model controls + 9 best-of-breed v3.0 pillars + Narsil 3 primitives |
| Entrypoint & CLI modes | `Sources/agy-cu/main.swift` | Concurrent stdio dispatch, `--osa-worker`, `--profile full\|minimal`, `--daemon [--node-port <p>]`, `--connect [--autostart]`, `--cli status\|apps\|reap\|replay\|export-fault\|recipes\|approvals\|approve <id>` |
| Native unit test suite | `Sources/agy-cu-tests/main.swift` | 511 deterministic checks across v2.x, v3.0, hardening regressions, and all 5 v3.1.0 NOCA controls |
| v3 benchmark harness | `benchmarks/bench_v3.mjs` | Measures schema bytes, concurrent reads, Unix-socket daemon IPC, journal replay, and warm `--osa-worker` vs subprocess Chrome `tabs` |
| Antigravity plugin & skill | `plugin/plugin.json`, `plugin/skills/computer-use/SKILL.md`, `scripts/install.sh` | Installs v3.1.0 (`16` full / `4` minimal MCP tools) to `~/.gemini/config/plugins/computer-use/` |
| Repros | `debrief/repros/smoke-v24-chrome-lifecycle.py`, `debrief/repros/verify-v25-deepseek-launch.py`, `debrief/repros/5-plancache-menu-statehash.swift`, `debrief/repros/verify-v31-inspirations-publish.py` | Live Chrome lifecycle check, public URL verifiers, and `PlanCache` menu `stateHash` repro |

## External artifacts (outside this repo)

- `/Users/johnsharpe/Work/launch-agy-cu/drafts/inspirations_v31_review.html`: Warm Paper review page (`visual-qa.mjs`: `0 finding(s)`). **PUBLISHED 2026-12-21** with `agy_cu_racecar_hero.png` (`1344×756`, `Mac Computer Use for Antigravity`): LinkedIn `https://www.linkedin.com/feed/update/urn:li:activity:7540877603138654209/` + Comment 1; X `https://x.com/8020principal/status/2135111796101157170` + Reply 1 `https://x.com/8020principal/status/2135112046773686306`.
- Gold-standard post bar (2026-12-21): `/Users/johnsharpe/.claude/projects/-Users-johnsharpe-Work/memory/posts-gold-standard-bar.md` (indexed in `MEMORY.md`), `/Users/johnsharpe/.claude/skills/tone-of-voice/SKILL.md`, `/Users/johnsharpe/Work/debrief/hal-voice/VOICE.md`.
- `/Users/johnsharpe/.claude/skills/de-clever/SKILL.md` (new) and `/Users/johnsharpe/.claude/skills/tone-of-voice/SKILL.md` (step 7 cross-reference).

## Key SHAs (`main`)

- `12608fa`: v3.0.0 debrief baseline.
- `e24430b`: v3.1.0 NOCA-inspired out-of-model controls (`WINDOW_OCCLUDED` + `expected_state_hash`/`expected_dom_hash`, single-use `ExactApprovalStore`, `RetainedAXStore` + 4-state `value_status`, `IdempotencyLedger` + tri-state `dispatch_status`, declarative `cu_chrome` `expect` receipts).
- `a04d31f`: v3.1.0 hardening fixes (`ExactApprovalStore` in-memory test isolation + cross-process `posixFlock` + fail-closed `issuePending`, `INVALID_SELECTOR` handling in `ChromeBridge.verifyExpect`, `verifyExpectedStateHash` refresh when `eventObserver` is off, `RetainedAXStore` window-scope cleanup; 511/511 tests).

## Run and verify

```bash
make test                         # Build release binary and run 511 native unit tests
make install                      # Stage, codesign, install binary + plugin + skill
node benchmarks/bench_v3.mjs      # Schema, IPC, concurrency, journal, and OSA worker bench
make bench-quick                  # Real Calculator/TextEdit checks + 13 held-out faults (idle desktop)
agy-cu --profile minimal          # Core 4 schema mode (-87.1% bytes)
agy-cu --daemon                   # Shared AF_UNIX daemon (0600, same-UID peer check)
agy-cu --cli reap                 # Sweep orphaned ephemeral tabs from crashed journals
agy-cu --cli approvals            # List pending exact-call approvals
agy-cu --cli approve <apr_id>     # Approve a single-use state-bound CONFIRM_REQUIRED call
```

Verification status (2026-12-21 PT, commit `a04d31f`):
- `make test`: `511/511 passed, 0 failed` (exit `0`, zero Swift compiler warnings; only CLT linker search-path warnings; `~/.cache/agy-cu/approvals.json` absent after suite run).
- `node benchmarks/bench_v3.mjs`: `profile_schemas` `21,691 B` -> `2,803 B` (`-87.1%`); `concurrent_reads` `8/8 ok` in `61.22 ms`; `daemon_ipc` `0.023 ms` p50 (`0.019 ms` min, 39 pings); `journal_fold` 200 events in `51.23 ms`; `chrome_tabs_osa` warm `94.81 ms` vs subprocess `176.22 ms` (`1.86x` faster).
- `make install`: installed v3.1.0 to `~/.gemini/config/plugins/computer-use/bin/agy-cu`; `--cli status` reports `version: "3.1.0"`, `ok: true`; `--cli approvals` reports `count: 0`, `ok: true`.
- Backup zip: `/Users/johnsharpe/Backups/agy-computer-use/agy-computer-use-20261221-1226-7d14466.zip` (`1708 KB`, `63 files`, `HEAD 7d14466`, `--no-drive`).

## Known limits

- macOS 14+ only; custom WebGL/canvas UIs and native drag-and-drop require foreground scope (`background: false`).
- `cu_script` cannot forcibly preempt an infinite JS loop mid-bytecode (`maxLeakedWorkers = 4` fails closed).
- `chrome_cdp` requires Chrome launched with `--remote-debugging-port=9222`; otherwise `ChromeCDPClient` negative-caches the unreachable port (2s TTL) and routes through `--osa-worker`.
- `make bench-quick` (idle desktop live Calculator/TextEdit + 13 held-out fault traps) was not run on v3.1.0.
- Pre-v3.1.0 live MCP host sessions retain their old binary until restarted.
- `ResourceLeaseTable.acquireTab` exists and is unit-tested, but not yet wired into `cu_chrome` handlers.

## Decisions in force

- Keep `ChromeBridge.isCDPLoopbackHost` for denylist checks and `ChromeBridge.isStrictLoopbackConnectHost` for outbound CDP allowlists.
- Reject symlinks on app-owned leaf directories (`outputsDir`, `RecipeStore.rootDir`/parent, `ExactApprovalStore` leaf dir/file/lock) without rejecting macOS system ancestors (`/tmp`, `/var`).
- Fail closed on `--node-port` when `AGY_CU_NODE_TOKEN` is missing/blank, on `PolicyRule` when `policy.json` fails to parse, and on `ExactApprovalStore` when `approvals.json` is corrupt, symlinked, or drifted.
- Default `ExactApprovalStore(storePath: startEventTap ? defaultStorePath : nil)` so tests never pollute `~/.cache/agy-cu/approvals.json`.
- External social posts refer to `agy-cu` as `"an open MIT Mac engine"` in post bodies (actual repo name/link in Comment 1 / Reply 1), following the 2026-12-21 Gold-Standard Post Bar (`de-clever`, AI-literate plain-English opener, fresh-reader check, 16:9 Warm Paper visual with top heading + subtitle + decals, collaborative tone, explicit credit, `You:Me >= 1.5:1`).
