# Next steps: agy-computer-use

Updated 2026-12-18. Ordered by value. Each item: why, first action, owner if known.

## Do next

1. **Re-run `make bench-quick` on HEAD (`6971c94`) in an idle desktop window — Owner: Founder or Agent.** Why: reruns on `162840b` and `4445065` hit live desktop input (`USER_TOOK_OVER`: `10/13`, `12/13`, `11/13`), leaving `e3c5bc0` as the last clean `13/13` idle benchmark. First action: run `make -C /Users/johnsharpe/Work/agy-computer-use bench-quick` while mouse/keyboard are idle.
2. **Restart pre-`6971c94` host sessions — Owner: Founder.** Why: running sessions retain pre-install binaries until restarted. First action: open a fresh session and check `cu_status` returns `version: "2.5.0"`.

## Resolved (2026-12-18)

- All v2.5.0 review findings (`#1`–`#14`) resolved and pushed across `92b62f6` and `4445065` (`osacompile` across 13 ChromeBridge AppleScripts, runaway JSC worker cap, in-flight tab protection & `chromeCleanupLock`, `DispatchGroup.wait()` + `_exit(0)` signal teardown, pure-translation `translatedPoint` & `handleScroll` check, `runOsascriptSimple` timeout & concurrent pipe drain, advertised-only `AXEngine.performAction`, overlay `clipRect` exemptions, `cu_system` `dry_run` int/enum validation + `final` tier classification, and implicit-cleanup `checkUserViewing: true`).
- Menu `PlanCache` `stateHash` invariance, cached menu re-capture in `ActionRunner`, `allWindowIds(minDimension: 50)` filter for `cg_window_id`, `failureResponse` `include_menus` parity, and real entry-point integration tests resolved and pushed at `6971c94` (`271/271 passed, 0 failed`).
- Live Calculator ephemeral open → `cu_release` and Chrome lifecycle (`smoke-v24-chrome-lifecycle.py`) smoke checks passed on installed release binary.

## Open questions

None.
