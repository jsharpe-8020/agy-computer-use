# Session 2026-12-18: DeepSeek CLI + agy-cu MCP Friction Fixes

Asked: open `dsh` with `agy-cu`, add `deepseek` CLI command, fix DeepSeek's friction list, debrief.
Delivered: `/Users/johnsharpe/.local/bin/deepseek` (REPL + one-shot + `web`), `agy-cu` `68b970e`, fix `4046ae3`, saved `#5` repro `debrief/repros/5-plancache-menu-statehash.swift`.
Test suite: `make test` and `/tmp` -> `268/268 passed, 0 failed` (exit `0`, includes peer's uncommitted `runV252HardeningTests`); `deepseek` repros + live `"Reply with exactly: OK"` -> exit `0`.

## State re-checked at close

| item | evidence |
|---|---|
| Installed `agy-cu` | `~/.gemini/config/plugins/computer-use/bin/agy-cu` (`version: "2.5.0"`, `ax: true`, `screen_recording: true`, `tier: "ax+vision+capture"`) |
| MCP `initialize` | `instructions_bytes: 1419` (up from `1358` at `4046ae3`) |
| `deepseek` CLI | `/Users/johnsharpe/.local/bin/deepseek`, `py_compile` exit `0`, live `"Reply with exactly: OK"` -> `OK` |
| `dsh web` / `3080` | `PORT_3080_FREE`, `NO_DSH_PROCS` |
| Chrome tabs | `cu_chrome(tabs)` -> `4` user tabs |
| Step 5b | skipped (no local context-index on macOS) |

## Review findings (`68b970e` at `c0ab81f`, plus `deepseek`)

Clone `/tmp/agy-cu-review-deepseek/repo` baseline: `255/255 passed` (exit `0`). Every finding below was re-run before fixing.

| # | sev | where | defect | trigger | repro | triage |
|---|---|---|---|---|---|---|
| 1 | high | `deepseek:26` | `WEB_URL_RE` swallowed ANSI/punctuation into `?token=` | Colored/quoted stdout | `repro_web_url.py` -> `\u001b[0m`, `).`, `",` | fix now |
| 2 | med | `deepseek:294` | `run_chat` discarded turn rc | `dsh` error in chat | `repro_chat_and_args.py` -> `rc=0` | fix now |
| 3 | med | `deepseek:172` | `run_repl_turn` omitted `--` before `prompt` | Prompt starting with `-` | `dash_prompt` -> `unknown option` | fix now |
| 4 | med | `deepseek:217` | Forced `\n` per `text` chunk; dropped differing `final` | Chunked/progress `text` | `Hello \nworld!\n` | fix now |
| 5 | med | `Session.swift:837` | Menu `cu_run` hashes menus; bare replay misses `PlanCache` | Menu cache replay | `5-plancache-menu-statehash.swift` | next step |
| 6 | low | `deepseek:328` | `main()` loaded Keychain before `web`/`chat --help` | `--help` w/o key | `web_help_needs_keychain` -> `rc=1` | fix now |
| 7 | low | `deepseek:61` | Whitespace `BASETEN_API_KEY` skipped Keychain | Exported `"   "` | `whitespace_key` -> `'   '` | fix now |
| 8 | low | `deepseek:63` | `security` lacked `timeout=` | Locked Keychain | `FAKE_SECURITY_MODE=hang` | fix now |
| 9 | low | `deepseek:301` | `has_approval` scanned past `--` | `-p -- --approval-policy` | `oneshot_dd_approval` | fix now |
| 10 | low | `MCPProtocol.swift:13` | Instructions said uninvoked arrows are rejected | LLM reading rules | `validateJavaScript("() => 42") = SUCCESS` | fix (`4046ae3`) |

Mutation pass: reverting all 5 production wirings in `68b970e` still passed `255/255` because `runV251DeepSeekFrictionTests` tests pure helpers; tracked in `NEXT-STEPS.md`.

Not reproduced / inspection-only: `allWindowIds` in `new_window` lacks size filter; `run_web` does not reap async `open` or SIGKILL ignored `SIGTERM`; wrapped `dsh web` URLs are unmatched. Not reachable: `chromeProc == nil` in `new_window` (`Session.swift:2310`); empty `--session-id ""` (`if session_id:`).

## Fixes applied

- `deepseek` (`#1`–`#4`, `#6`–`#9`): ANSI strip + strict token regex; propagate `last_rc`; `--` before REPL prompt; contiguous `text` streaming + differing `final.text`; skip Keychain for `web`/`chat --help`; `.strip()` on `BASETEN_API_KEY`; `security` `timeout=10`; stop `has_approval` at `--`. Verified: all 10 fake-PATH cases green, timeout exited `1` at `10.05s`, live `deepseek "Reply with exactly: OK"` -> `OK`.
- `#10` (`4046ae3`, index-blob commit): clarified uninvoked arrow `JSON.stringify` note in `MCPProtocol.swift` + `main.swift`. Verified: `268/268 passed`.

## Learning folded back

- `CLAUDE.md` pointer present. Retro entry appended to `retro-archive.md`.

## Action log

- Created `/Users/johnsharpe/.local/bin/deepseek` (`from __future__ import annotations` for Python 3.9).
- Pushed `68b970e` (`251/251`, installed, live `deepseek` confirmed injected `instructions`).
- Reviewed in `/tmp/agy-cu-review-deepseek`, verified repros, applied fixes, saved `#5` repro, removed exact scratch path.
- Committed `4046ae3` via index blob (peer edits untouched).
