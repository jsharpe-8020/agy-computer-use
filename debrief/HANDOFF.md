# Hand-off: agy-computer-use

Updated 2026-12-18. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety engine | `Sources/AgyCUCore/` (`ScriptEngine.swift`, `AXEngine.swift`, `ChromeBridge.swift`, `OwnedResources.swift`, `InputEngine.swift`, `CaptureEngine.swift`, `Policy.swift`, `Session.swift`, `MCPProtocol.swift`, `ActionRunner.swift`) | `cu_script` (JSC), BFS clip-rect AX walker, menu shortcuts, `cu_system`, risk tiers, `HeldInputTracker`, `WINDOW_CHANGED`, `CAPTURE_BUSY`, session-owned tab auto-closing, v2.5.0 |
| Native unit test suite | `Sources/agy-cu-tests/main.swift` | 255 deterministic safety, JSC, OpenDive, tab lifecycle, `osacompile`, review-fix, and protocol checks |
| Antigravity plugin & skill | `plugin/plugin.json`, `plugin/skills/computer-use/SKILL.md`, `scripts/install.sh` | Installs v2.5.0 (`16` MCP tools) to `~/.gemini/config/plugins/computer-use/` |
| Launch & lifecycle repros | `debrief/repros/smoke-v24-chrome-lifecycle.py`, `debrief/repros/verify-v25-deepseek-launch.py`, `debrief/repros/5-plancache-menu-statehash.swift` | Live Chrome smoke check, public URL verifier (`--bad-url` exits `1`), and menu `PlanCache` `stateHash` repro |
| DeepSeek CLI wrapper | `/Users/johnsharpe/.local/bin/deepseek` | Interactive multi-turn REPL (`deepseek` / `deepseek chat`), one-shot (`-p`/stdin), and `deepseek web` (loads Keychain `BASETEN_API_KEY`, opens Chrome cleanly) |
| DeepSeek CLI demo deliverables | `/Users/johnsharpe/work/launch-agy-cu/deepseek-harness-demo/` | `deepseek-agy-cu-demo.mp4` (`8.847s`, `1920x1080`), `poster.png`, `frame_01..04.png`, `index.html`, `drafts/`, `v25_head_to_head.json`, `task_receipts.json`, `published_receipts.json` |
| Published launch posts (2026-12-18) | X `@8020principal` (`status/2134166675033637291`–`2134167209870282808`), LinkedIn `ugcPost:7539933369736871937` | 5-post X video thread + LinkedIn video post (3 verbatim comments) |
| Backup zip archive | `/Users/johnsharpe/Backups/agy-computer-use/agy-computer-use-20261218-2340-93a4d72.zip` | Offline archive (`1455 KB`, `49 files` at `93a4d72`, `--no-drive`) |

## Run and verify

```bash
make test         # Build release binary and run 255 native unit tests
make install      # Stage, codesign, install binary + plugin + auto-routing skill
make bench-quick  # Real Calculator/TextEdit checks + 13 held-out faults (idle desktop)
```

Verification status (2026-12-18 PT, code SHA `92b62f6`):
- `make test`: `255/255 passed, 0 failed` (exit `0`), including `/usr/bin/osacompile` across 11 `ChromeBridge` AppleScripts (now includes `navigateScript()`).
- CWD-independent check from `/tmp`: `255/255 passed, 0 failed` (exit `0`).
- `make install`: installed `agy-cu` v2.5.0 at `~/.gemini/config/plugins/computer-use/bin/agy-cu` (`--cli status` `ok: true`, `version: "2.5.0"`, `initialize.instructions` `1,419 B`).
- `68b970e` + `4046ae3` (DeepSeek CLI/MCP fixes): `make test` + `/tmp` -> `268/268 passed, 0 failed` (exit `0`, includes peer's uncommitted `runV252HardeningTests`); live `deepseek` reads injected `agy_cu` instructions; `/Users/johnsharpe/.local/bin/deepseek` verified on all 8 review fixes + live `"Reply with exactly: OK"`.
- Tab auto-closing live stdio check (SHA `162840b`): `extract_page(close_after: true)` and `SIGTERM` exit both closed Chrome tabs cleanly (`0` `example.com` tabs left).
- `python3 debrief/repros/verify-v25-deepseek-launch.py`: exit `0` (`LINKEDIN status=200 has_phrase=True`, `X_TCO status=301` → repo, `GITHUB status=200 has_v25=True`); `--bad-url` red-run exited `1`.
- `make bench-quick`: clean idle baseline from `e3c5bc0` (`13/13` traps, AX `5.225 ms`, Calculator 9-op `108.7 ms`, HID abort `17.744 ms`). Reruns on `162840b` hit live desktop input (`USER_TOOK_OVER`: `10/13` then `12/13`), so `e3c5bc0` artifacts remain in `benchmarks/`.
- Media probe (`AVURLAsset`): `deepseek-agy-cu-demo.mp4` `8.847s`, `1920x1080`, `13.70 fps`, `~121 frames`.
- Step 5b: `no local context-index on macOS`.

## Known limits

- macOS 14+ only; custom WebGL/canvas UIs and native drag-and-drop require foreground scope (`background: false`).
- Deferred review items `#2` (remaining scripts), `#5`–`#11`, `#13` are listed in `NEXT-STEPS.md` (including `atomicJSScript`/`closeTabsBatchScript` AppleScript rebinding, idle reaper concurrency, signal/EOF teardown race, and pure-translation `WINDOW_CHANGED`).
- `cu_script` `while(true){}` timeout resets the JS context cleanly but leaks the runaway OS `Thread` + `JSVirtualMachine` until process exit (`#4` partial).
- Pre-`92b62f6` host sessions keep their old binary until restarted.

## Decisions in force

- Ready Player One / Hal ethos (`~/Work/debrief/hal-voice/VOICE.md`) is the active default (design intent, no gamer cosplay). Claim builder authorship plainly in 1–2 `I`/`my` words while keeping You:Me above `1.5:1`.
- LinkedIn publishing requires explicit `<p><br></p>` spacer paragraphs (`p.length === 2 * N - 1`) and `<= 1,200` chars per comment (`plugin/skills/computer-use/SKILL.md`, `6ff0ba6`).
- Chrome `new_tab`/`new_window` default `ephemeral: true` and auto-close on `close_after: true`, `cu_release()`, `SIGTERM`/`SIGINT`/`SIGHUP`, and `AGY_CU_TAB_IDLE_TTL_SEC` (`600`s default).
