# Session log: 2026-12-21 — agy-cu v3.1.0 NOCA Controls & Inspiration Drafts

Repo: `/Users/johnsharpe/Work/agy-computer-use` (`12608fa..a04d31f`, branch `main`).
External artifacts: `/Users/johnsharpe/Work/launch-agy-cu/drafts/` (drafts only, nothing posted), `/Users/johnsharpe/.claude/skills/de-clever/SKILL.md`.

## Asks and decisions

1. Evaluated NVIDIA NOCA (`NVIDIA/NOCA`, Apache 2.0, arXiv `2612.29645`) vs `agy-cu` v3.0.0; kept `agy-cu` for daily Mac use and implemented 5 NOCA-inspired out-of-model controls (`e24430b`).
2. Drafted LinkedIn + X inspiration and ELT-impact posts covering v0 -> v3.1.0 across 8 open-source projects (`Claude Code`, `OpenAI Skydive`, `DeepSeek dsh-cua`, `OpenDive fastcu`, `OpenHands`, `AlexsJones/narsil`, `Gemini CLI`, `NVIDIA NOCA`), including live DeepSeek usage, `"time"` instead of `"months"`, `"open MIT Mac engine"` naming, and the closing question `"What open-source projects are you drawing inspiration from?"`.
3. Installed global `/de-clever` skill (`/Users/johnsharpe/.claude/skills/de-clever/SKILL.md`), cross-referenced from `tone-of-voice/SKILL.md`.
4. Generated 16:9 `AGY-CU` race-car hero image (`agy_cu_racecar_hero.png`, all 8 decals verified after `NGCA` -> `NOCA` fix) and staged Warm Paper review page `inspirations_v31_review.html`.

## Review findings and triage

Reviewer subagent (`171a7578-7f5f-4dc8-aeb7-b81c05582b66`) stalled in `thinking` after completing its isolated build and partial audit; stopped cleanly, scratch directories scanned for symlinks and deleted. Five verified code findings plus three Visual QA HTML findings were triaged and fixed directly:

| sev | location | finding & repro | action |
|---|---|---|---|
| high | `ControlPlane.swift`, `Session.swift:235`, `agy-cu-tests/main.swift:1388,1558` | `make test` wrote 4 synthetic `cu_system(shut_down)`/`restart` records into real `~/.cache/agy-cu/approvals.json`; `NSHomeDirectory()` ignores `HOME=` | **fix now** (`a04d31f`): `storePath: String?` in-memory when `startEventTap == false`; switched 2 test `CUSession()` calls to `startEventTap: false`; `~/.cache/agy-cu/approvals.json` absent after suite |
| high | `ControlPlane.swift`, `Session.swift:374,826,2419` | `ExactApprovalStore` lacked cross-process `flock`, and `issuePending` swallowed corrupt JSON/symlink errors with `try?` | **fix now** (`a04d31f`): added `withFileLock` reusing `posixFlock`, made `issuePending` throwing, fail-closed catch in `Session.swift` |
| med | `ChromeBridge.swift:2422,2517` | Invalid CSS selectors in `ChromeExpectSpec` threw uncaught `SyntaxError` in `querySelectorAll` | **fix now** (`a04d31f`): wrapped `buildExpectVerificationJS` checks in `try/catch` emitting `INVALID_SELECTOR`; immediate `INVALID_PARAMS` in `verifyExpect` |
| med | `Session.swift:427` | `verifyExpectedStateHash` skipped refresh when `eventObserver.isRunning == false`, comparing stale `lastSnapshot` | **fix now** (`a04d31f`): changed guard to `!eventObserver.isRunning \|\| ...` |
| low | `Session.swift:1265,1355` | Retained snapshots were not cleared on `handleScope` window change or checked against active `scopedWindowId` | **fix now** (`a04d31f`): clear on window change + reject cross-window `snapshot_id` reads + `cu_release` regression test |
| med | `inspirations_v31_review.html` | `visual-qa.mjs` flagged 5 issues: dark-mode contrast (`1.02:1`/`2.20:1`), 2x enlarged hero (`1344px` at `1632px`), 390px overflow (`414px`) | **fix now**: overrode 9 `--hf-*` vars on `html:root, body`, capped `.hero-img` at `672px`, added `flex-wrap`/`overflow-wrap: anywhere` (`0 finding(s)`) |

## Verification proof

- `make test` (`a04d31f`): exit `0`, `511/511 passed, 0 failed`, zero Swift compiler warnings, `~/.cache/agy-cu/approvals.json` absent post-run.
- `node benchmarks/bench_v3.mjs`: exit `0`; schema `21,691 B -> 2,803 B (-87.1%)`, `8/8` concurrent reads `61.22 ms`, daemon IPC p50 `0.023 ms`, 200-event journal replay `51.23 ms`, warm OSA `94.81 ms` vs subprocess `176.22 ms` (`1.86x`).
- `make install`: installed v3.1.0 at `~/.gemini/config/plugins/computer-use/bin/agy-cu`; `--cli status` `ok: true, version: "3.1.0"`; `--cli approvals` `count: 0, ok: true`.
- Copy graders (unchanged drafts): `linkedin_inspirations_v31.txt` `You:Me=6.00`, `grade=6.0`, `tone-check 0 hits`, `lint_copy PASS`; `x_inspirations_v31.txt` `You:Me=2.00`, `grade=3.4`, `tone-check 0 hits`, `lint_copy PASS`.
- `visual-qa.mjs` (`inspirations_v31_review.html`): exit `0`, `0 finding(s)` across 1 page.
- Step 5b: no local context-index on macOS.
