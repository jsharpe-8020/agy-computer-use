# Session 2026-12-17: agy-cu-v240-lifecycle-ux

Asked: Update `agy-cu` (`cu_chrome`, `cu_apps`, `cu_release`) to close browser windows/tabs and opt-in apps opened for a job on completion, run adversarial reviews (Gemini 4 Carbon High + Fable Claude Code), improve speed/accuracy/UX empathy, push `main`, and run `/session-debrief`. Delivered: `v2.4.0` committed (`fffd265` + review fixes `5bb9edd`), installed & signed at `~/.gemini/config/plugins/computer-use/`, pushed to `origin/main` (`5bb9edd` next). Test suite at close: `make -C /Users/johnsharpe/Work/agy-computer-use test`, `176/176 passed, 0 failed`.

## State re-checked at close

| item | evidence |
|---|---|
| `agy-cu` installed binary & `status` | `--cli status` -> `version: "2.4.0", ok: true, ax: true, screen_recording: true`; earlier pre-18:52 host processes still hold `2.3.0` |
| CWD-independent test suite | `(cd /tmp && swift run --package-path /Users/johnsharpe/Work/agy-computer-use -c release agy-cu-tests \| tail -n 5)` -> `176/176 passed, 0 failed` |
| Live Chrome lifecycle smoke | `python3 debrief/repros/smoke-v24-chrome-lifecycle.py` -> Flow A (`0.662s`), Flow B `new_window` (`0.648s`, `window_index: 2`), `close_window`, EOF sweep `exit 0`; 5 baseline tabs intact |

## Review findings (fresh clone `/private/tmp/agy-cu-review-v24` at `fffd265`, deleted cleanly)

| # | severity | where | defect | trigger (reach) | repro | observed / expected | triage |
|---|---|---|---|---|---|---|---|
| 1 | high | `ChromeBridge.swift:528-534` | `focusTabScript(background: false)` ended `repeat` with `end ignoring` | Foreground `cu_chrome(focus_tab)` (normal) | `repros/01-focus-tab-fg-applescript.sh` -> `-2741` / `exit=0` | Fix now (`5bb9edd`) |
| 2 | high | `Policy.swift:468,484` | Missed `Don’t Save` (`U+2019`) and `meta`/`super` modifiers | AppKit dialog or `meta+q` (normal/misuse) | `repros/02-policy-dont-save-and-meta-q.sh` -> `nil` / `CONFIRM_REQUIRED` | Fix now (`5bb9edd`) |
| 3 | high | `Session.swift:1397-1495,1548` | `cu_apps(close, scope:"app")` or `window_id` closed pre-existing app/window | `cu_apps(open)` then `close` (normal) | `repros/03-cu-apps-close-preexisting.sh` -> `terminated` / `OUT_OF_SCOPE` | Fix now (`5bb9edd`) |
| 4 | medium | `ChromeBridge.swift:315,2410` | `d <= Double(Int.max)` trapped on `2^63`; `\x1F` in `<title>` shifted US fields | Crafted `<title>` + overflow int (misuse) | `repros/04-parse-applescript-int-overflow.sh` -> `SIGTRAP 133` / `nil` | Fix now (`5bb9edd`) |
| 5 | medium | `ChromeBridge.swift:1502`, `Session.swift:2017` | `closeWindow` passed `""` `expectedHost` and didn't pin skipped tabs | Navigated tab in `new_window` (normal) | `repros/05-action-runner-and-docs-drift.sh` | Fix now (`5bb9edd`) |
| 6 | medium | `ActionRunner.swift:657` | `resolveInitialBinding` passed URL to `isBrowserOrElectron` & `webOnly: false` | 2-step `cu_run` ref rebuild (normal) | `repros/05-action-runner-and-docs-drift.sh` | Fix now (`5bb9edd`) |
| 7 | medium | `Session.swift:129-202,700,1604` | Signal `shutdownCleanup` read unlocked `sessionCapturePaths`/`originalAXFlags` | Signal during observe/scope (normal) | `sed` inspection (pinned-only) | Fix now (`5bb9edd`) |
| 8 | low | `Session.swift:1408-1457` | `cu_apps(close, window_id, allow_unowned:true)` without PID returned `already_terminated` | Explicit unowned window close (normal) | `sed` inspection (pinned-only) | Fix now (`5bb9edd`) |
| 9 | low | `CLAUDE.md:2`, `README.md:105,149` | Docs drifted at `v2.3.0` / `140` tests | Reading repo docs (normal) | `repros/05-action-runner-and-docs-drift.sh` | Fix now (`5bb9edd`) |

Not reproduced: `NaN`/`Infinity`/`1e300`/`5.36870912E+8` crash in `parseAppleScriptInt` (`nil`/`536870912`), `normalizedHost` `|` injection (`""`), compile errors in the other 10 Chrome scripts (`osacompile exit 0`). Not reachable: empty `normalizedHost` bypass on `about:blank` (`validateNavigationURL` requires http/https), precision loss above `2^53` for Chrome 32-bit `SessionID`, `<50ms` `lastLiveFrontmostCheck` human Cmd+Tab race.

## Fixes applied

- `#1–#9` (`5bb9edd`): Fixed `end repeat` (`ChromeBridge.swift:533`), `Int(exactly:)` + `\x1F` title sanitization + trusted field ordering, `closeWindow` `expectedHost` + skipped-tab pinning, `U+2019` curly apostrophe + `meta`/`super` modifiers (`Policy.swift`), `ActionRunner.resolveInitialBinding` `webOnly`/`isBrowser`, `CUSession.verifyAppCloseOwnership` + PID lookup + `stateLock` synchronization (`Session.swift`), `CLAUDE.md`/`README.md`, plus 11 regression checks (`main.swift`). Proof: `176/176 passed`, repros `01–05` flipped green, `smoke-v24-chrome-lifecycle.py` exited `0`.

## Learning folded back

- `CLAUDE.md` pointer: updated (`v2.4.0`). Project skill: `plugin/skills/computer-use/SKILL.md` updated for `v2.4.0`. Retro entry: appended `retro-archive.md`.

## Action log

- Ran Carbon High + Fable reviews; implemented `OwnedResources`, lifecycle cleanup, Findings #6/#7, and focus/AX optimizations (`fffd265`); caught live Chrome frontmost `new_window` `index 1` bug via `smoke-v24-chrome-lifecycle.py`; pushed `fffd265` to `origin/main`; reviewed `fffd265` in isolated clone, fixed `#1–#9` (`5bb9edd`), re-installed signed binary, backed up zip, and noted `no local context-index on macOS`.
