# Session Log: agy-computer-use v2.5.1 Hardening & PlanCache Fixes

Date: 2026-12-18 (PT)
Repo: `/Users/johnsharpe/Work/agy-computer-use`
Commits: `4445065` (review hardening), `6971c94` (menu `PlanCache` `stateHash` & `allWindowIds` filter)

## Summary

Resolved every remaining deferred review finding from v2.5.0 (`#2`, `#4`–`#11`, `#13`) plus follow-up item `#6` (menu `PlanCache` `stateHash` invariance, cached menu re-capture, `allWindowIds(minDimension: 50)`, `failureResponse` `include_menus` parity, and integration tests). Rebuilt, verified (`271/271` unit tests including CWD-independent `/tmp` run), installed v2.5.0 binary (`1,685,904` bytes), and passed live Calculator ephemeral and Chrome lifecycle smoke checks.

## Changes

- `4445065`:
  - `#2` `ChromeBridge.swift`: pinned `matchedWinId`/`matchedTabId` and re-resolved by ID before close/execute across `closeTabScript`, `closeTabsBatchScript` (refreshed `isFront`/`frontActiveId` per iteration), `atomicJSScript`, `atomicJSFileScript`; extracted `closeWindowAllowUnownedScript` and `listWindowTabsScript`.
  - `#4` `ScriptEngine.swift`: bounded `maxLeakedWorkers = 4` + `WorkerBox` decrement so runaway timed-out JS threads fail closed with `SCRIPT_TIMEOUT` and recover cleanly on exit.
  - `#5` `OwnedResources.swift` + `Session.swift`: refcounted `inFlightChromeTabIds` (`beginChromeTabWork`/`endChromeTabWork`), serialized reaper/release/shutdown closing with `chromeCleanupLock` (`withLock` in async `handleRelease`).
  - `#6` `Session.swift` + `Sources/agy-cu/main.swift`: `cleanupStarted` + `DispatchGroup.wait()` in `shutdownCleanup`, `_exit(0)` in `SIGTERM`/`SIGINT`/`SIGHUP` handlers.
  - `#7` `Session.swift`: `translatedPoint` origin shift for pure window translation across `handleClick`, `handleScroll` (now checks geometry), and `handleDrag`.
  - `#8` `Session.swift`: `runOsascriptSimple` bounded timeout (4.0s default) with concurrent stdout/stderr pipe drain and `SIGTERM` → `SIGKILL`.
  - `#9` `AXEngine.swift`: `resolveAdvertisedAction` restricts `performAction` strictly to advertised actions and blocks `AXDelete`/`delete`.
  - `#10` `AXEngine.swift`: `unclippedOverlayRoles` + `shouldExemptFromClipRect` exempts `AXMenu`, `AXMenuBar`, `AXMenuBarItem`, `AXMenuItem`, `AXSheet`, `AXPopover`, `AXDrawer`, and descendants (`nextClip = nil`).
  - `#11` `Session.swift`: `cu_system` validates action, `volume_set` (string or non-bool int `0..100`), and `dark_mode_set` before `dry_run`; `dry_run` on `final`-tier actions reports `would_block: true` + `block_code: "CONFIRM_REQUIRED"` (default non-dry-run still throws `CONFIRM_REQUIRED`).
  - `#13` `Session.swift`: `shouldCheckUserViewing` always guards active user tabs during implicit reaper/shutdown cleanup.
  - `debrief/repros/smoke-v24-chrome-lifecycle.py`: version assertion updated from `== "2.4.0"` to `>= (2, 4, 0)`.
- `6971c94`:
  - `AXEngine.swift`: `computeStateHash` ignores `menu.*` nodes; `allWindowIds(forPid:minDimension:)` filters tiny helper/tooltip windows in both `CGWindowListCopyWindowInfo` and AX fallback.
  - `ActionRunner.swift`: re-captures `currentSnap` with `includeMenus: true` on cached menu hits; added `"include_menus": effectiveIncludeMenus` to `failureResponse` (real bug caught by the new integration test).
  - `Session.swift`: `cu_chrome(new_window)` passes `minDimension: 50` when matching `cg_window_id`.
  - `Sources/agy-cu-tests/main.swift`: added 4 item-`#6` integration tests (`271/271` total).

## Verification

- `make -C /Users/johnsharpe/Work/agy-computer-use test`: exit `0`, `271/271 passed, 0 failed` (zero Swift compiler warnings).
- `cd /tmp && /Users/johnsharpe/Work/agy-computer-use/.build/release/agy-cu-tests`: exit `0`, `271/271 passed, 0 failed`.
- `make -C /Users/johnsharpe/Work/agy-computer-use install`: exit `0`, `1,685,904` bytes at `~/.gemini/config/plugins/computer-use/bin/agy-cu`, `--cli status` `ok: true`, `version: "2.5.0"`.
- Live Calculator ephemeral smoke test (`open` `background: true, ephemeral: true` → `cu_release`): PASS (`pid 53767`, `window_id 28299` closed cleanly).
- Live Chrome smoke test (`python3 debrief/repros/smoke-v24-chrome-lifecycle.py`): exit `0` (Flow A, Flow B, EOF cleanup; baseline 6 tabs intact).
- `make bench-quick` on `4445065`: interrupted by live desktop input (`D4 first_err: USER_TOOK_OVER`, `11/13` traps); immediately restored `benchmarks/results.{csv,json}` via `git checkout --` so clean `e3c5bc0` baseline (`13/13`) remains untouched.
