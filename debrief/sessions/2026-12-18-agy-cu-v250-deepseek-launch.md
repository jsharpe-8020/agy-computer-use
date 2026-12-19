# Session 2026-12-18: agy-cu v2.5.0 + DeepSeek CLI Launch

Asked: wire `agy-cu` into `dsh`, upgrade to v2.5.0 + OpenDive `fastcu`, fix tab closing, publish X/LinkedIn hero posts, persist rules, debrief.
Delivered: v2.5.0 (`e3c5bc0`, `162840b`, `6ff0ba6`, sibling `68b970e`, fixes `92b62f6`), live X + LinkedIn posts, `verify-v25-deepseek-launch.py`, updated skills.
Test suite: `make test` -> `255/255 passed, 0 failed` (exit `0`); `/tmp` CWD-independent run -> `255/255 passed` (exit `0`).

## State re-checked at close

| item | evidence |
|---|---|
| Installed binary | `~/.gemini/config/plugins/computer-use/bin/agy-cu` (`1,640,032 B`, `version: "2.5.0"`) |
| Open Chrome tabs | `cu_chrome(tabs)` -> `3` user tabs; zero demo/publish tabs |
| Public URLs | `verify-v25-deepseek-launch.py` -> exit `0` (`LI=200`, `t.co=301`, `GH=200`); `--bad-url` -> exit `1` |
| Hero MP4 | `AVURLAsset`: `8.847s`, `1920x1080`, `13.70 fps`, `~121 frames` (`963,866 B`) |
| `bench-quick` | `e3c5bc0` idle `13/13` (AX `5.225 ms`, Calc `108.7 ms`, HID `17.744 ms`); `162840b` hit `USER_TOOK_OVER` |
| Context index | `no local context-index on macOS` |

## Review findings (`06d90b3..6ff0ba6`, clone `/tmp/agy-cu-review-v25`)

| # | sev | where | defect | repro | triage |
|---|---|---|---|---|---|
| 1 | high | `ChromeBridge.swift:551,561,777` | `set index to 1` before reading IDs | `osascript` `BEFORE=200/202\|AFTER=100/202` | fix (`92b62f6`) |
| 2 | high | `ChromeBridge.swift:1105+` | `repeat with w`/`tItem` index rebinding | `osascript` reorder -> wrong ID | `navigate` fixed (`92b62f6`); rest deferred |
| 3 | high | `ScriptEngine.swift:125-198` | `try/catch` ran `cu.*` post-fatal & overwrote | stdio `id=2` (`calls:2`), `id=10` | fix (`92b62f6`) |
| 4 | med | `ScriptEngine.swift:32-318` | `RunState` race; no exec lock; loop thread leak | stdio `id=11` `while(true){}` | lock fixed (`92b62f6`); leak deferred |
| 5 | med | `Session.swift:193-277` | Reaper races active `cu_chrome`/shutdown | inspection | next step |
| 6 | med | `main.swift:29-46` | Signal exits early during EOF cleanup | inspection | next step |
| 7 | med | `Session.swift:929,1263,2084` | Translation clicks stale ref; scroll skips check | inspection | next step |
| 8 | med | `Session.swift:1411-1425` | `runOsascriptSimple` lacks timeout/drain | inspection | next step |
| 9 | low | `AXEngine.swift:1176` | `performAction` accepts unadvertised names | inspection | next step |
| 10 | low | `AXEngine.swift:888,993` | BFS `clipRect` drops popover/sheet/menu | inspection | next step |
| 11 | low | `Session.swift:1463,1492` | `cu_system` `dry_run` int `50`; throws `final` | stdio `id=13`, `id=3` | next step |
| 12 | low | `Session.swift:2469` | `close_window` skipped `expectedHostForClose` | inspection | fix (`92b62f6`) |
| 13 | low | `Session.swift:214,271` | `openedInForeground` skips viewing guard | inspection | next step |
| 14 | low | `README.md:22` | Stale `15 MCP tools` (actual `16`) | `grep` vs `tools/list` | fix (`92b62f6`) |

## Fixes applied (`92b62f6`)

- `#1`/`#2-navigate`: `focusTabScript(bg:false)`, `newTabScript(bg:false)`, and extracted `navigateScript()` capture IDs before mutating and re-resolve by ID (`osacompile` + 2 tests).
- `#3`/`#4`: `ScriptEngine` adds `execLock`, locked `RunState`, `setFatalErrorIfNil`, post-fatal refusal across `__agyCall`/`inspect`/`sleep`, post-invoker cancel check (2 tests).
- `#12`/`#14`: `close_window` uses `expectedHostForClose`; `README.md` updated to `16` tools, `255/255` tests.

## Learning folded back

- `CLAUDE.md` -> v2.5.0. Updated: `tone-of-voice/SKILL.md`, `VOICE.md`, `publish-x-linkedin/SKILL.md`, `social-demo-publishing/SKILL.md`, `plugin/skills/computer-use/SKILL.md` (`6ff0ba6`). Appended `retro-archive.md`.

## Action log

- Pushed `e3c5bc0`, `162840b`, `6ff0ba6`; sibling pushed `68b970e` (`251/251`).
- Published X (`2134166675033637291`–`2134167209870282808`) and LinkedIn `ugcPost:7539933369736871937` (founder fixed spacing; 3 verbatim comments).
- Reviewed in `/tmp/agy-cu-review-v25` (removed exact path); pushed `92b62f6` (`255/255`, installed `1,640,032 B`).
