# Next steps: agy-computer-use

Updated 2026-12-21. Ordered by value. Each item: why, first action, owner if known.

## Do next

1. **Review and approve v3.1.0 inspiration drafts — Owner: Founder.** Why: 4 de-clevered, graded drafts and the `AGY-CU` race-car hero image are staged only (nothing posted; `inspirations_v31_review.html` passes `visual-qa.mjs` with `0 finding(s)`). First action: open `/Users/johnsharpe/Work/launch-agy-cu/drafts/inspirations_v31_review.html`, pick Approve / Edit / Hold per card, and return exported feedback before running `publish-x-linkedin`.
2. **Restart pre-v3.1 live MCP host sessions — Owner: Founder.** Why: running IDE/terminal `agy-cu` processes retain the pre-v3.1 binary until restarted. First action: open a fresh session and confirm `cu_status` reports `version: "3.1.0"`.
3. **Run `make bench-quick` on idle desktop (v3.1.0) — Owner: Founder or Agent.** Why: confirms live Calculator/TextEdit checks and 13 held-out fault traps on `a04d31f` without cursor/keyboard interference (`USER_TOOK_OVER`). First action: run `make -C /Users/johnsharpe/Work/agy-computer-use bench-quick` while mouse and keyboard are idle.
4. **Optional: benchmark live CDP WebSocket fast path — Owner: Founder or Agent.** Why: `chrome_cdp` was verified against loopback mocks and unit tests; live Chrome runs without `--remote-debugging-port=9222`. First action: launch scratch Chrome with `--remote-debugging-port=9222` and time `console_errors`, `network_errors`, and `eval`.
5. **Optional: wire `ResourceLeaseTable.acquireTab` into `cu_chrome` — Owner: Agent.** Why: window leases are wired in `handleScope`; per-tab leases enable concurrent multi-agent tab edits via `--daemon`. First action: acquire/release `tabId` around mutating `cu_chrome` actions in `Session.swift`.

## Resolved (2026-12-21)

- Shipped `agy-cu` v3.1.0 (`e24430b`) with all 5 NOCA-inspired out-of-model controls and hardened them in `a04d31f` (511/511 unit tests, zero Swift warnings, zero `~/.cache/agy-cu/approvals.json` test leakage, `bench_v3.mjs` `1.86x` warm OSA speedup, `0.023 ms` daemon IPC p50).
- Staged 4 graded/de-clevered LinkedIn and X drafts + verified hero PNG + Visual-QA-clean HTML review page in `/Users/johnsharpe/Work/launch-agy-cu/drafts/`.
- Installed global `/de-clever` skill at `/Users/johnsharpe/.claude/skills/de-clever/SKILL.md`.

## Open questions

None.
