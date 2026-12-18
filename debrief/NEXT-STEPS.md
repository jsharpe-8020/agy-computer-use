# Next steps: agy-computer-use

Updated 2026-12-17. Ordered by value. Each item: why, first action, owner if known.

## Do next

1. **Restart any pre-v2.4.0 host sessions when ready to pick up `v2.4.0` MCP schemas — Owner: Founder.** Why: Existing long-lived `agy-cu` child processes spawned before `18:52` still serve `v2.3.0` (`cu_status` check) until that host opens a new session. First action: start a fresh host session and confirm `cu_status` returns `version: "2.4.0"`.
2. **Re-run `make bench-quick` on v2.4.0 in an idle desktop window — Owner: Founder or Agent.** Why: GUI benchmarks last ran on `41a861f` (`13/13` faults) before AppleScript text (`c17eca4`), security hardening (`0a9d2fd`), and v2.4.0 lifecycle/focus changes. First action: run `make -C /Users/johnsharpe/Work/agy-computer-use bench-quick` when keyboard/mouse are idle.
3. **Smoke-test `cu_apps(open, ephemeral: true)` + `cu_apps(close)` on a benign GUI app (e.g., Calculator) — Owner: Founder or Agent.** Why: v2.4.0 app close safety is unit-tested (`176/176`) and background-repro tested, while live desktop GUI open/close remains untested to avoid foreground intrusion. First action: run an idle stdio test opening Calculator with `ephemeral: true` and verifying `cu_release` closes it cleanly.
4. **Approve Items 1–4 in `learning_proposal.md` for `SKILL.md` & publishing skills — Owner: Founder.** Why: Item 1 captures `cu_chrome(eval)` invoked-IIFE and active-tab `<video>` decode lessons in source before the next `make install`. First action: review `learning_proposal.md`.

## Open questions

| question | who can answer | blocks |
|---|---|---|
| Approve Items 1–4 in `learning_proposal.md`? | Founder | `computer-use` & `~/Work` publishing skill updates |

## Deferred findings from review

None from the v2.4.0 (`fffd265`) review: all 9 findings (`#1`–`#9`) were verified and fixed at `5bb9edd`.
