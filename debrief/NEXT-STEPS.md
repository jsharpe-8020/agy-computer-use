# Next steps: agy-computer-use

Updated 2026-12-17. Ordered by value. Each item: why, first action, owner if known.

## Do next

1. **Fix `EventTapWatchdog` frontmost PID freshness in CLI mode (Finding #7, deferred, medium) — Owner: Agent.** Why: `EventTapWatchdog.swift:209-217` moved to `NSWorkspace.shared.frontmostApplication` + notification observer while `agy-cu` blocks on `readLine()` without pumping `RunLoop.main`, so `cachedFrontmostPid` can stay stale during window switches in `background: true`. First action: inspect `AXEngine.liveFrontmostApp()` (`AXEngine.swift:238`) and wire a non-blocked frontmost poll or periodic runloop check on `coexistMode` key events.
2. **Re-run `make bench-quick` on `0a9d2fd` in an idle desktop window — Owner: Founder or Agent.** Why: GUI benchmarks last ran on `41a861f` (`13/13` faults) before the AppleScript text fix (`c17eca4`) and security hardening (`0a9d2fd`). First action: run `make -C /Users/johnsharpe/work/agy-computer-use bench-quick` when keyboard/mouse are idle.
3. **Decide whether to guard AppleScript numeric scientific notation (Finding #6, deferred, medium) — Owner: Agent.** Why: Chrome `.sdef` returns `text` for tab `id`, yet any numeric AppleEvent descriptor `>= 536870912` formats as `5.36870912E+8` in AppleScript (`ChromeBridge.swift:179,184,211-212`). First action: reproduce via [debrief/repros/6-applescript-large-int.sh](repros/6-applescript-large-int.sh) and format numbers cleanly if Chrome ever emits numeric descriptors.
4. **Apply approved `/learn` items to `plugin/skills/computer-use/SKILL.md` — Owner: Agent (after founder approval).** Why: Item 1 of the pending `/learn` proposal captures the `cu_chrome(eval)` invoked-IIFE rule and active-tab `<video>` decode tip in source before `make install`. First action: wait for founder reply on `learning_proposal.md`.

## Open questions

| question | who can answer | blocks |
|---|---|---|
| Approve Items 1–4 in `learning_proposal.md`? | Founder | `computer-use` & `~/Work` publishing skill updates |

## Deferred findings from review

- **Finding #6 (`ChromeBridge.swift:179,184,211-212`, medium):** Numeric AppleScript values `>= 536870912` emit scientific notation (`5.36870912E+8`); deferred because Chrome `.sdef` declares `id` as `text`. Repro: `debrief/repros/6-applescript-large-int.sh`.
- **Finding #7 (`EventTapWatchdog.swift:209-217`, `main.swift:58-62`, medium, pinned-only):** `NSWorkspace` activation notifications do not pump when `main()` blocks on `readLine()`. Deferred for live GUI verification.
