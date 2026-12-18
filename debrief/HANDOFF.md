# Hand-off: agy-computer-use

Updated 2026-12-17. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety engine | `Sources/AgyCUCore/` (`OwnedResources.swift`, `ChromeBridge.swift`, `Policy.swift`, `Session.swift`, `EventTapWatchdog.swift`, `AXEngine.swift`, `InputEngine.swift`, `ActionRunner.swift`, `MCPProtocol.swift`) | AX/ScreenCaptureKit perception, transactional `cu_run`, `ChromeBridge`, `ForegroundLock`, session-owned Chrome/app lifecycle cleanup, v2.4.0 |
| Native unit test suite | `Sources/agy-cu-tests/main.swift` | 176 deterministic safety, lock, ownership, AppleScript compile, and protocol checks |
| Antigravity plugin & auto-routing skill | `plugin/plugin.json`, `plugin/skills/computer-use/SKILL.md`, `scripts/install.sh` | Installs v2.4.0 binary to `~/.gemini/config/plugins/computer-use/` |
| v2.4.0 Chrome lifecycle repro | `debrief/repros/smoke-v24-chrome-lifecycle.py` | Non-intrusive live MCP stdio smoke check (`new_tab`, auto-target `eval`, `cu_release`, `new_window`, `close_window`, EOF sweep) |
| Launch repro & demo deliverables | `/Users/johnsharpe/Work/debrief/repros/verify-agy-cu-launch-2026-12-17.py`, `/Users/johnsharpe/Work/launch-agy-cu/quad-demo/` | Logged-out public verifier and 4-window quad-demo assets |
| Learning proposal artifact | `/Users/johnsharpe/.gemini/antigravity-cli/brain/6517484f-1c6e-415e-94ed-596fafd2ad4d/learning_proposal.md` | Pending founder decision on skill updates; not saved inside this repo |
| Backup zip archive | `/Users/johnsharpe/Backups/agy-computer-use/agy-computer-use-20261217-1937-86fabce.zip` | Offline archive (`1341 KB`, `44` files at `86fabce`, `--no-drive`) |

## Run and verify

```bash
make test         # Build release binary and run 176 native unit tests
make install      # Stage, codesign, install binary + plugin + auto-routing skill
make bench-quick  # Real Calculator/TextEdit checks + 13 held-out faults (last run at 41a861f)
```

Verification status (2026-12-17 PT, SHA `5bb9edd`):
- `make test`: `176/176 passed, 0 failed` (exit `0`), including `/usr/bin/osacompile` compilation across all 10 generated `ChromeBridge` AppleScripts.
- CWD-independent check (`(cd /tmp && swift run --package-path /Users/johnsharpe/Work/agy-computer-use -c release agy-cu-tests | tail -n 5)`): `176/176 passed, 0 failed` (exit `0`).
- `make install`: installed `agy-cu` v2.4.0 to `~/.gemini/config/plugins/computer-use/bin/agy-cu` (`--cli status` `ok: true`, `version: "2.4.0"`). Already-open host sessions started before `make install` keep their pre-install binary until restarted.
- Live Chrome stdio smoke check (`python3 debrief/repros/smoke-v24-chrome-lifecycle.py`, exit `0` against Chrome with 5 baseline tabs):
  - Flow A: `new_tab(background: true, wait_ready: true)` (`0.662s`) → auto-targeted `eval` without `tab_id` → `cu_release()` closed only the owned scratch tab, leaving all 5 user tabs untouched.
  - Flow B: `new_window(background: true, wait_ready: true)` (`0.648s`, `window_index: 2` behind user's front window) → `close_window` (`window_closed: true`) → EOF stdin sweep closed second scratch tab cleanly (`rc=0`).
- `make bench-quick`: last run at `41a861f` (`13/13` faults, `184.5 ms` Calculator 9-op); not re-run on v2.4.0 to avoid touching foreground GUI.
- Step 5b: `no local context-index on macOS`.

## Known limits

- Custom WebGL/canvas UIs and native drag-and-drop still require foreground scope (`background: false`).
- Auto-closing Chrome windows created by `cu_chrome` leaves user-viewing tabs (`active tab of front window` when Chrome is frontmost), navigated host tabs, and `beforeunload`-prompted tabs pinned and open rather than destroying user work; explicit `force: true` can override viewing/host checks on owned targets.
- Live `cu_apps(open, ephemeral: true)` → `cu_apps(close)` was verified in unit/repro checks (`dummy` background app & `verifyAppCloseOwnership`) and not run live against desktop GUI apps during debrief.

## Known dead ends

- Passing an uninvoked arrow (`() => ...`) into `cu_chrome(eval)`: `evalWrapperJS` returns the function itself, which `JSON.stringify` drops so `"result"` disappears. Pass a plain expression or invoked IIFE `(() => { ... })()`.
- Using `prototype` inside `cu_chrome(eval)`: blocked by `validateJavaScript`. Use `cu_chrome(upload_file)` or `execCommand` instead.

## Decisions in force

- Keep `Mail` (`com.apple.mail`) and `Messages` (`com.apple.mobilesms`) on the immutable hard denylist in `Policy.swift`, while aligning `README.md` to name Rex/Antigravity/Claude Desktop rather than blocking IDE hosts like VS Code.
- Chrome `new_tab`/`new_window` default `ephemeral: true` (swept on `cu_release`/EOF unless pinned); `cu_apps(open)` defaults `ephemeral: false` (opt-in auto-close, never force-terminating pre-existing apps/dirty windows).
