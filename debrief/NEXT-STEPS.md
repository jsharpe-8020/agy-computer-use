# Next steps: agy-computer-use

Updated 2026-12-18. Ordered by value. Each item: why, first action, owner if known.

## Do next

1. **Re-run `make bench-quick` on v2.4.0 in an idle desktop window — Owner: Founder or Agent.** Why: GUI benchmarks last ran on `41a861f` (`13/13` faults) before AppleScript text (`c17eca4`), security hardening (`0a9d2fd`), and v2.4.0 lifecycle/focus improvements. First action: run `make -C /Users/johnsharpe/Work/agy-computer-use bench-quick` when keyboard/mouse are idle.
2. **Smoke-test `cu_apps(open, ephemeral: true)` + `cu_apps(close)` on a benign GUI app (e.g., Calculator) — Owner: Founder or Agent.** Why: v2.4.0 app lifecycle guards are unit-tested (`165/165`), while live smoke verification in this turn stayed strictly non-intrusive on background Chrome tabs/windows. First action: run an idle stdio test opening Calculator with `ephemeral: true` and verifying `cu_release` closes it cleanly.
3. **Apply approved `/learn` items to `plugin/skills/computer-use/SKILL.md` — Owner: Agent (after founder approval).** Why: Item 1 of the pending `/learn` proposal captures the `cu_chrome(eval)` invoked-IIFE rule and active-tab `<video>` decode tip in source before `make install`. First action: wait for founder reply on `learning_proposal.md`.

## Open questions

| question | who can answer | blocks |
|---|---|---|
| Approve Items 1–4 in `learning_proposal.md`? | Founder | `computer-use` & `~/Work` publishing skill updates |

## Resolved in v2.4.0

- **Finding #6 (`ChromeBridge.swift`):** Implemented `ChromeBridge.parseAppleScriptInt` handling both standard 64-bit integer strings and AppleScript scientific notation (`5.36870912E+8`).
- **Finding #7 (`EventTapWatchdog.swift`):** Coexist-mode key events and `arm()` now refresh frontmost PID via `frontmostPidProvider` (`AXEngine.liveFrontmostApp()`) with a 50ms monotonic cache outside the lock, eliminating `NSWorkspace` notification staleness under blocking `readLine()`.
- **CWD-independent unit test run (`Sources/agy-cu-tests/main.swift`):** Resolved `plugin/plugin.json` relative to `#filePath` so `(cd /tmp && swift run --package-path ... agy-cu-tests)` passes `165/165`.
