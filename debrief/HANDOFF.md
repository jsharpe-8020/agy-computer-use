# Hand-off: agy-computer-use

Updated 2026-12-17. Read with `NEXT-STEPS.md` and `LEARNINGS.md` in this folder.

## What exists

| component | path | purpose |
|---|---|---|
| Core library & safety engine | `Sources/AgyCUCore/` (`ChromeBridge.swift`, `Policy.swift`, `Session.swift`, `EventTapWatchdog.swift`) | AX/ScreenCaptureKit perception, transactional `cu_run`, `ChromeBridge`, `ForegroundLock` |
| Native unit test suite | `Sources/agy-cu-tests/main.swift` | 140 deterministic safety, lock, AppleScript, and protocol checks |
| Antigravity plugin & auto-routing skill | `plugin/plugin.json`, `plugin/skills/computer-use/SKILL.md`, `scripts/install.sh` | Installs v2.3.0 binary to `~/.gemini/config/plugins/computer-use/` |
| Launch repro & demo deliverables | `/Users/johnsharpe/Work/debrief/repros/verify-agy-cu-launch-2026-12-17.py`, `/Users/johnsharpe/Work/launch-agy-cu/quad-demo/` | Logged-out public verifier and 4-window quad-demo assets |
| Learning proposal artifact | `/Users/johnsharpe/.gemini/antigravity-cli/brain/6517484f-1c6e-415e-94ed-596fafd2ad4d/learning_proposal.md` | Pending founder decision on skill updates; not saved inside this repo |
| Backup zip archive | `/Users/johnsharpe/Backups/agy-computer-use/agy-computer-use-20261217-1659-28a4af4.zip` | Offline archive (`1275 KB`, `41` files at `28a4af4`, `--no-drive`) |

## Run and verify

```bash
make test         # Build release binary and run 140 native unit tests
make install      # Stage, codesign, install binary + plugin + auto-routing skill
make bench-quick  # Real Calculator/TextEdit checks + 13 held-out faults (last run at 41a861f)
```

Verification status (2026-12-17 PT, SHA `0a9d2fd`):
- `make test`: `140/140 passed, 0 failed` (exit `0`).
- `make install`: installed `agy-cu` v2.3.0 to `~/.gemini/config/plugins/computer-use/bin/agy-cu` + smoke-tested `cu_status` (`ok: true`) and `cu_chrome(eval)` on background Chrome.
- `make bench-quick`: last run at `41a861f` (`13/13` faults, `184.5 ms` Calculator 9-op); not re-run after `c17eca4`/`0a9d2fd` to avoid touching foreground GUI.
- Step 5b: `no local context-index on macOS`.

## Known limits

- Running `swift run --package-path <repo> -c release agy-cu-tests` outside the repo root fails 1 test (`plugin/plugin.json` lookup uses `currentDirectoryPath`); always run via `make -C /Users/johnsharpe/work/agy-computer-use test`.
- Custom WebGL/canvas UIs and native drag-and-drop still require foreground scope (`background: false`).

## Known dead ends

- Passing an uninvoked arrow (`() => ...`) into `cu_chrome(eval)`: `evalWrapperJS` returns the function itself, which `JSON.stringify` drops so `"result"` disappears. Pass a plain expression or invoked IIFE `(() => { ... })()`.
- Using `prototype` inside `cu_chrome(eval)`: blocked by `validateJavaScript`. Use `cu_chrome(upload_file)` or `execCommand` instead.

## Decisions in force

- Keep `Mail` (`com.apple.mail`) and `Messages` (`com.apple.mobilesms`) on the immutable hard denylist in `Policy.swift`, while aligning `README.md` to name Rex/Antigravity/Claude Desktop rather than blocking IDE hosts like VS Code. Revisit only if a dedicated Opt-In mail workflow is designed.
