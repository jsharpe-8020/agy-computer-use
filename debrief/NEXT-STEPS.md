# Next steps: agy-computer-use

Updated 2026-12-21. Ordered by value. Each item: why, first action, owner if known.

## Do next

1. **Restart pre-v3.1 live MCP host sessions — Owner: Founder.** Why: running IDE/terminal `agy-cu` processes keep the old binary until restarted. First action: open a fresh session and confirm `cu_status` reports `version: "3.1.0"`.
2. **Run `make bench-quick` on idle desktop (v3.1.0) — Owner: Founder or Agent.** Why: confirms Calculator/TextEdit checks and 13 held-out fault traps on v3.1.0 without live cursor/keyboard interference (`USER_TOOK_OVER`). First action: run `make -C /Users/johnsharpe/Work/agy-computer-use bench-quick` while mouse and keyboard are idle.
3. **Optional: benchmark live CDP WebSocket fast path — Owner: Founder or Agent.** Why: `chrome_cdp` was verified against loopback mock servers and unit tests, while live Chrome runs without `--remote-debugging-port=9222`. First action: launch a scratch Chrome instance with `--remote-debugging-port=9222` and verify `cu_chrome(action:'console_errors')`, `network_errors`, and `eval` `<5 ms` round-trips.
4. **Optional: wire `ResourceLeaseTable.acquireTab` into `cu_chrome` — Owner: Agent.** Why: window leases are wired and leak-fixed in `handleScope`; wiring per-tab leases enables concurrent multi-agent tab edits through `--daemon`. First action: acquire/release `tabId` around mutating `cu_chrome` actions inside `Session.swift`.

## Resolved (2026-12-21)

- Shipped `agy-cu` v3.1.0 with all 5 NOCA-inspired out-of-model controls (`ControlPlane.swift`, `AXEngine.swift`, `ChromeBridge.swift`, `ActionRunner.swift`, `Session.swift`, `MCPProtocol.swift`, `main.swift`):
  1. Pre-click `WINDOW_OCCLUDED` hit-test + `expected_state_hash` (native) + in-page FNV-1a 64-bit `expected_dom_hash` (Chrome, excludes passwords).
  2. Single-use, state-bound `ExactApprovalStore` (`confirm_token`, `--cli approvals`, `--cli approve <id>`, `0600`, symlink-refused).
  3. `RetainedAXStore` progressive zero-IPC reads on `cu_observe` (`snapshot_id`, `search`, `expand_ref`, `inspect_ref`, `read_text_ref`) + 4-state `value_status`.
  4. `IdempotencyLedger` + tri-state `dispatch_status` (`dispatched` | `not_dispatched` | `uncertain`) + automatic epoch advance on `uncertain`.
  5. Declarative `cu_chrome` `expect` postcondition receipts (`ChromeExpectSpec`, `buildExpectVerificationJS`, `verifyExpect`).
- Verified `make test`: `504/504 passed, 0 failed` (exit `0`, zero Swift warnings); `node benchmarks/bench_v3.mjs`: `-87.1%` schema bytes (`21,691` -> `2,803`), `0.033 ms` daemon IPC p50, `8/8` concurrent reads in `65.14 ms`, `66.47 ms` journal replay, `1.53x` warm `--osa-worker`.

## Open questions

None.
