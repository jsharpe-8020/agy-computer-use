# Session 2026-12-17: agy-cu-v230-quad-launch

Asked: Harden `agy-cu` v2.3.0, shoot 4-window quad demo, publish approved 5-post X thread (`@8020principal`), schedule Friday 8:00 AM PT LinkedIn post + blank-line fix, propose `/learn` edits, and run `/session-debrief`. Delivered: `agy-cu` `0a9d2fd` (`140/140`), X thread live (`1/5`–`5/5`), LinkedIn `Scheduled (1)` verified, `/learn` proposal artifact awaiting approval. Test suite at close: `make -C /Users/johnsharpe/work/agy-computer-use test`, `140/140 passed, 0 failed`.

## State re-checked at close

| item | evidence |
|---|---|
| `agy-cu` installed binary & Chrome `eval` | `cu_status` -> `version: 2.3.0, ok: true`; `cu_chrome(tabs)` + safe `eval` -> `ok: true` |
| X 5-post thread + `t.co` redirect + GitHub | `verify-agy-cu-launch-2026-12-17.py` -> `GREEN_RUN_EXIT=0` (`RED_RUN_EXIT=1`) |
| Signed-in LinkedIn `Scheduled (1)` card | `cu_chrome(eval)` -> `Posting Fri, Dec 18, 2026 at 8:00 AM`, `hasDoubleBr: true`, `imgCount: 1` |
| Comment 1 wakeup daemon | `manage_task(list)` -> `task-2362` (`cron (2 8 18 12 *)`, `isDaemon: true`) |
| `quad-demo.mp4` on disk | `mdls` -> `1920x1080`, `20s`, `4,290,643` bytes |

## Review findings (fresh clone `/tmp/agy-cu-review-20261217` at `c17eca4`, deleted cleanly)

| # | severity | where | defect | trigger (reach) | repro | observed / expected | triage |
|---|---|---|---|---|---|---|---|
| 1 | high | `ChromeBridge.swift:106-144` | `validateJavaScript` bypassed by `/**/`, `\u0063`, `(0, fetch)`, `"coo"+"kie"`, `{cookie=""}` | Crafted eval snippet (misuse) | `swiftc` `JSContext` check -> `sid=abc` / expected `DENIED_APP` | Fix now (`0a9d2fd`) |
| 2 | high | `Policy.swift:325-395` | `.env.example` bypassed sibling `.env`; `chromeSensitiveSignals` lacked `.env` | Tab combining `.env` & `.env.example` (misuse) | `sensitiveWindowReason` -> `nil` / expected non-nil | Fix now (`0a9d2fd`) |
| 3 | medium | `Session.swift:370,1349` | `ForegroundLock` leaked after throwing/unscoped `cu_chrome`/`cu_apps(open)` | Failed `cu_chrome(new_tab, background:false)` (normal) | `ForegroundLock.acquire()` -> `ACTION_FAILED` / expected free | Fix now (`0a9d2fd`) |
| 4 | medium | `ChromeBridge.swift:82-88` | CDP `:9222` block missed `localhost.`, `0.0.0.0`, `[::ffff:127.0.0.1]`, `127.0.0.2` | Alternate loopback URL (misuse) | `validateTargetURL` -> `success()` / expected `DENIED_APP` | Fix now (`0a9d2fd`) |
| 5 | medium | `Policy.swift:25-100`, `README.md:63,156` | `Mail`/`Messages` permitted despite README denylist; README named IDEs | Default `SecurityPolicy` check (normal) | `authorizeApp(Mail/Messages)` -> `success()` / expected denied | Fix now (`0a9d2fd`) |
| 6 | medium | `ChromeBridge.swift:179,184,211` | AppleScript integers `>= 536870912` emit `5.36870912E+8` | Numeric Chrome ID `>= 2^29` | `debrief/repros/6-applescript-large-int.sh` -> `real`, `E+8` | Next step |
| 7 | medium | `EventTapWatchdog.swift:209`, `main.swift:58` | `NSWorkspace` observer un-pumped under `readLine()` CLI | Focus switch while `background: true` (normal) | Pinned-only inspection | Next step |

Not reproduced: mixed-case schemes, userinfo CDP URLs, symlink `.env` upload bypass, boolean-to-int JSON coercion, SHA-256 mismatch (`claude_heldout_faults.json`). Considered, not reachable: cross-realm iframe `HTMLInputElement.prototype.click`, `Optional.none` breaking `JSONCodec`, trailing `//` comment breaking wrapper parens.

## Fixes applied

- `#1–#5` (commit `0a9d2fd`): Added `isCDPLoopbackHost`, `unescapeJSSequences`, `stripJSComments`, `foldJSStringConcatenations`, indirect `fetch`/`eval` & `cookie` literal checks in `ChromeBridge.swift`; removed `.env.example` global bypass, added `accounts.google` + `.env` parity and blocked `com.apple.mail`/`com.apple.mobilesms` in `Policy.swift`; added `defer` lock cleanup in `Session.swift`; synced `README.md`; added 5 red-first regression tests in `Sources/agy-cu-tests/main.swift`. Proof: `make test` `140/140 passed, 0 failed`, `make install` smoke test `ok: true`.

## Learning folded back

- `CLAUDE.md` pointer: added. Project skill: `/learn` proposal written at `learning_proposal.md` (awaiting approval). Retro entry: count-2 `JSON.stringify` drop rule promoted to `review-checklist.md`; archived in `retro-archive.md`.

## Action log

- Re-shot 4-window Chrome demo (`quad-demo.mp4`), passed copy/tone/lint gates, published X thread `1/5`–`5/5`, scheduled LinkedIn Fri Dec 18 8:00 AM PT, fixed TipTap blank returns (`11` `<p>` blocks -> `<br><br>`), queued Comment 1 daemon `task-2362`, reviewed `c17eca4` in isolated clone, fixed #1–#5 (`0a9d2fd`), checked `visual-qa` on `quad-demo/index.html` (`13` dark-mode `feedback.js` contrast findings), backed up repo zip, noted `no local context-index on macOS`.
