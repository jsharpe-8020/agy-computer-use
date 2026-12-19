# Next steps: agy-computer-use

Updated 2026-12-18. Ordered by value. Each item: why, first action, owner if known.

## Do next

1. **Finish remaining AppleScript ID-pinning fixes (`#2`, HIGH) — Owner: Agent.** Why: `navigate`, `focusTab(bg:false)`, and `newTab(bg:false)` are fixed at `92b62f6`, but `atomicJSScript`, `atomicJSFileScript`, `closeTabScript`, `closeTabsBatchScript`, and `closeWindow` still reuse `repeat with w in windows` / `tItem` index specifiers (TOCTOU risk under z-order or tab shifts; `closeTabsBatchScript` snapshots `frontActiveId` once). First action: capture `winId`/`tabId` inside loops, re-resolve by ID before `execute`/close, and re-read `frontActiveId` per iteration.
2. **Harden idle tab reaper, signal exit & `cu_system` (`#5`, `#6`, `#8`, MEDIUM) — Owner: Agent.** Why: `reapIdleEphemeralTabs()` can race active `cu_chrome` calls (tab touched after call, not before) and `shutdownCleanup`; `SIGTERM` returns early if EOF cleanup is in progress then calls `exit(0)`; `runOsascriptSimple` lacks a timeout/concurrent pipe drain. First action: touch tabs before `chromeBridge.*`, serialize reaper/shutdown closing, wait for in-progress cleanup in signal handler, and add bounded timeout to `runOsascriptSimple`.
3. **Re-run `make bench-quick` on HEAD (`92b62f6`) in an idle desktop window — Owner: Founder or Agent.** Why: `162840b` runs hit `USER_TOOK_OVER` (`10/13`, `12/13`), leaving `e3c5bc0` as the last clean `13/13` idle benchmark. First action: run `make -C /Users/johnsharpe/work/agy-computer-use bench-quick` while mouse/keyboard are idle.
4. **Fix `WINDOW_CHANGED` pure-translation click offset & `handleScroll` check (`#7`, MEDIUM) — Owner: Agent.** Why: moving a window without resizing skips `WINDOW_CHANGED` while clicking stale `beforeSnap` coordinates; `handleScroll` omits `verifyWindowGeometryUnchanged`. First action: add origin delta adjustment or reject translation in `validateWindowGeometry` and check geometry in `handleScroll`.
5. **Restart pre-`92b62f6` host sessions & smoke-test `cu_apps(open, ephemeral: true)` — Owner: Founder.** Why: running sessions retain pre-install binaries until restarted; live GUI app open/close remains unit-only. First action: open a fresh session and check `cu_status` returns `version: "2.5.0"`.
6. **Fix menu `PlanCache` `stateHash` mismatch (`#5`, MEDIUM) & strengthen `68b970e` wiring tests — Owner: Agent.** Why: menu `cu_run` caches under `stateHash` with menu nodes while bare replay hashes without them (`debrief/repros/5-plancache-menu-statehash.swift`); `runV251DeepSeekFrictionTests` checks pure helpers rather than `execute`/`handleRun`/`resolveWindow`/`new_window` (and `allWindowIds` lacks a size filter for `cg_window_id`). First action: separate menu nodes or store `include_menus` on cache entries, and add integration tests calling real entry points.

## Open questions

| question | who can answer | blocks |
|---|---|---|
| Should `openedInForeground: true` (`#13`) keep `checkUserViewing: true` inside idle reaper / signal-exit cleanup? | Founder | Tab auto-close policy when user focused a tab |
| Should `cu_system(action: "shut_down", dry_run: true)` (`#11`) classify `risk_tier: "final"` without throwing `CONFIRM_REQUIRED`? | Founder | Consistent `dry_run` contract |

## Deferred findings from v2.5.0 (`6ff0ba6`) review

- `#2` (remaining scripts), `#4` (uninterruptible runaway JS worker `Thread` leak on timeout), `#5`–`#8` (MEDIUM), `#9` (`performAction` unadvertised action names), `#10` (BFS `clipRect` pruning `AXPopover`/`AXSheet`/`AXDrawer`/context `AXMenu`), `#11` (`cu_system` `dry_run` integer `value: 50` validation + `final` contract), `#13` (`openedInForeground` vs `SKIPPED_USER_VIEWING`). Fixed at `92b62f6`: `#1`, `#2` (`navigate`), `#3`, `#4` (`RunState` lock + `execLock`), `#12`, `#14`.
