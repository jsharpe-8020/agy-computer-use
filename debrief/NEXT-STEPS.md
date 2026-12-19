# Next steps: agy-computer-use

Updated 2026-12-19. Ordered by value. Each item: why, first action, owner if known.

## Do next

1. **Restart pre-v3.0 live MCP host sessions — Owner: Founder.** Why: running IDE/terminal `agy-cu` processes (`22758`, `77821`, `79589`, `84163` observed pre-install) keep the old binary until restarted. First action: open a fresh session and confirm `cu_status` reports `version: "3.0.0"` and `drivers`.
2. **Run `make bench-quick` on idle desktop (`6fe5293`) — Owner: Founder or Agent.** Why: confirms Calculator/TextEdit checks and 13 held-out fault traps on v3.0.0 without live cursor/keyboard interference (`USER_TOOK_OVER`). First action: run `make -C /Users/johnsharpe/Work/agy-computer-use bench-quick` while mouse and keyboard are idle.
3. **Optional: benchmark live CDP WebSocket fast path — Owner: Founder or Agent.** Why: `chrome_cdp` was verified against loopback mock servers and unit tests, while live Chrome runs without `--remote-debugging-port=9222`. First action: launch a scratch Chrome instance with `--remote-debugging-port=9222` and verify `cu_chrome(action:'console_errors')`, `network_errors`, and `eval` `<5 ms` round-trips.
4. **Optional: wire `ResourceLeaseTable.acquireTab` into `cu_chrome` — Owner: Agent.** Why: window leases are wired and leak-fixed in `handleScope`; wiring per-tab leases enables concurrent multi-agent tab edits through `--daemon`. First action: acquire/release `tabId` around mutating `cu_chrome` actions inside `Session.swift`.

## Resolved (2026-12-19)

- Shipped v3.0.0 (`19eeea9`): all 9 best-of-breed harness pillars plus Narsil's 3 primitives (WAL `in_flight_intents`, persistent `DeadEndStore`, `EventObserver` AX cache) — zero external dependencies.
- Completed isolated adversarial review (`e13e258..19eeea9`) and fixed all 12 runtime-reproduced findings plus 8 static/race/lifecycle defects in `6fe5293` (`457/457 passed, 0 failed`, 0 Swift compiler warnings, reinstalled v3.0.0).
- Hardened CDP loopback allowlist (`isStrictLoopbackConnectHost`), tab-identity/decoy matching, `targetId` path-traversal rejection, passive ring-buffer secret redaction, fail-closed `PolicyRule` wiring, `OSAScriptCache` non-finite/huge timeout sanitization + `readBuffer` race fix, `StuckDetector` thrown `CUError` blocking, `cancelRequest` active-task guard, `SessionJournal` corrupt-journal preservation, `RecipeStore` single-pass rendering + hashed slugs + symlink refusal, `OutputGuard` symlink refusal, `RemoteNodeHub` duplicate eviction + `SO_NOSIGPIPE` + frame cap, `annotateNewElements` length-prefixed multiset delta, `InFlightTaskRegistry` leak fix, `CaptureEngine` warm-stream generation guard, and `Session.swift` journal/lease fixes.

## Open questions

None.
