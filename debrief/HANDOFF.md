# Hand-off: agy-computer-use

Updated 2026-12-18. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety engine | `Sources/AgyCUCore/` (`OwnedResources.swift`, `ChromeBridge.swift`, `Policy.swift`, `Session.swift`, `EventTapWatchdog.swift`, `AXEngine.swift`, `InputEngine.swift`, `ActionRunner.swift`, `MCPProtocol.swift`) | AX/ScreenCaptureKit perception, transactional `cu_run`, `ChromeBridge`, `ForegroundLock`, session-owned Chrome/app lifecycle cleanup, v2.4.0 |
| Native unit test suite | `Sources/agy-cu-tests/main.swift` | 165 deterministic safety, lock, ownership, AppleScript, and protocol checks |
| Antigravity plugin & auto-routing skill | `plugin/plugin.json`, `plugin/skills/computer-use/SKILL.md`, `scripts/install.sh` | Installs v2.4.0 binary to `~/.gemini/config/plugins/computer-use/` |
| Launch repro & demo deliverables | `/Users/johnsharpe/Work/debrief/repros/verify-agy-cu-launch-2026-12-17.py`, `/Users/johnsharpe/Work/launch-agy-cu/quad-demo/` | Logged-out public verifier and 4-window quad-demo assets |
| Learning proposal artifact | `/Users/johnsharpe/.gemini/antigravity-cli/brain/6517484f-1c6e-415e-94ed-596fafd2ad4d/learning_proposal.md` | Pending founder decision on skill updates; not saved inside this repo |
| Backup zip archive | `/Users/johnsharpe/Backups/agy-computer-use/agy-computer-use-20261217-1659-28a4af4.zip` | Offline archive (`1275 KB`, `41` files at `28a4af4`, `--no-drive`) |

## Run and verify

```bash
make test         # Build release binary and run 165 native unit tests
make install      # Stage, codesign, install binary + plugin + auto-routing skill
make bench-quick  # Real Calculator/TextEdit checks + 13 held-out faults (last run at 41a861f)
```

Verification status (2026-12-18 PT, v2.4.0):
- `make test`: `165/165 passed, 0 failed` (exit `0`).
- CWD-independent check (`(cd /tmp && swift run --package-path /Users/johnsharpe/Work/agy-computer-use -c release agy-cu-tests | tail -n 5)`): `165/165 passed, 0 failed` (exit `0`, resolved via `#filePath` lookup).
- `make install`: installed `agy-cu` v2.4.0 to `~/.gemini/config/plugins/computer-use/bin/agy-cu` (`--cli status` `ok: true`, `version: "2.4.0"`).
- Live Chrome stdio smoke verification (with Chrome running 5 pre-existing tabs):
  - Flow A: `cu_chrome(new_tab, background: true, wait_ready: true)` (`0.650s`) -> auto-targeted `cu_chrome(eval)` omitting `tab_id` -> `cu_release()` closed only the owned scratch tab (`closed_tab_ids: [1012617186]`), leaving all 5 user tabs untouched.
  - Flow B: `cu_chrome(new_window, background: true, wait_ready: true)` (`0.667s`, opened at `window_index: 2` behind front Chrome window) -> `cu_chrome(close_window)` (`reason: "window_closed"`, `window_closed: true`) -> EOF stdin close swept a second scratch tab (`rc=0`), leaving baseline Chrome tabs intact.
- `make bench-quick`: last run at `41a861f` (`13/13` faults, `184.5 ms` Calculator 9-op); not re-run in v2.4.0 to avoid touching foreground GUI.

## Known limits

- Custom WebGL/canvas UIs and native drag-and-drop still require foreground scope (`background: false`).
- Auto-closing Chrome windows created by `cu_chrome` leaves user-viewing tabs (`active tab of front window` when Chrome is frontmost), navigated host tabs, and `beforeunload`-prompted tabs pinned and open rather than destroying user work; explicit `force: true` can override viewing/host checks on owned targets.

## Known dead ends

- Passing an uninvoked arrow (`() => ...`) into `cu_chrome(eval)`: `evalWrapperJS` returns the function itself, which `JSON.stringify` drops so `"result"` disappears. Pass a plain expression or invoked IIFE `(() => { ... })()`.
- Using `prototype` inside `cu_chrome(eval)`: blocked by `validateJavaScript`. Use `cu_chrome(upload_file)` or `execCommand` instead.

## Decisions in force

- Keep `Mail` (`com.apple.mail`) and `Messages` (`com.apple.mobilesms`) on the immutable hard denylist in `Policy.swift`, while aligning `README.md` to name Rex/Antigravity/Claude Desktop rather than blocking IDE hosts like VS Code. Revisit only if a dedicated Opt-In mail workflow is designed.
