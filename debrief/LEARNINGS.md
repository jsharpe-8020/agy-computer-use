# Learnings: agy-computer-use

Durable facts, one line each, with the evidence that established them.

## Domain

- AppleScript `integer` values above `536870911` (`2^29 - 1`) overflow to `real` (`5.36870912E+8`), so Chrome tab/window IDs must be compared as `((id of tItem) as text)` in AppleScript (evidence: `ChromeBridge.swift`, `c17eca4`, live Chrome 64-bit `tab_id` `1012617036`).
- Substring JS and `.env` guards need canonical normalization before matching: JS comments (`document/**/.cookie`), `\u0063` escapes, `"coo"+"kie"`, comma-indirect `(0, fetch)(...)`, and mixed `.env.example` + `.env` titles bypassed string-only checks until normalized (evidence: `0a9d2fd`, `ChromeBridge.swift`, `Policy.swift`).

## Environment and tooling

- `ChromeBridge.evalWrapperJS` wraps caller JS inside `(() => { return ( <js> ); })()`, so uninvoked arrows `() => ...` return a function object that `JSON.stringify` drops; pass expressions or invoked IIFEs `(() => { ... })()` (evidence: `ChromeBridge.swift:910-916`).
- `ForegroundLock` tests must use `/private/tmp` (macOS `/tmp` is a symlink rejected by `O_NOFOLLOW` parent checks), and unscoped or failing foreground `cu_chrome` / `cu_apps(open)` calls must release `foregroundLock` in `defer` (evidence: `Session.swift:370-375,1350-1358`, `0a9d2fd`).
- Running `swift run --package-path <repo> -c release agy-cu-tests` from outside the repo now passes (`176/176`) after switching `plugin/plugin.json` resolution from CWD to `#filePath` (evidence: `Sources/agy-cu-tests/main.swift`, verified from `/tmp`).
- Chrome `make new window` places the new window at `index 1` (`front window`) even without `activate`; pushing `newWin` to `index = count of windows` when existing windows exist keeps it behind the user's active window and prevents `SKIPPED_USER_VIEWING` false positives when Chrome is frontmost (evidence: live `osascript` & `smoke_v24.py` on Chrome v2.4.0).
- In HIServices Accessibility headers on macOS SDK (`AXAttributeConstants.h`), window modified state is `kAXEditedAttribute` (`"AXEdited"`), not `kAXDocumentEditedAttribute` (evidence: v2.4.0 release build fix in `AXEngine.swift`).
- Blocking on `readLine()` in a CLI stdio loop starves `RunLoop.main` and `NSWorkspace` notifications; `EventTapWatchdog` uses `AXEngine.liveFrontmostApp()` (50ms cache) outside locks, and `main.swift` handles `SIGPIPE` + `SIGHUP` + EOF cleanup deterministically (evidence: `EventTapWatchdog.swift`, `main.swift`, v2.4.0).
- Generated AppleScript templates need `/usr/bin/osacompile` in unit tests: substring checks missed a mismatched `end ignoring` in `focusTabScript(background: false)` (`-2741` syntax error) until compiled directly (evidence: `ChromeBridge.swift:529-534`, `5bb9edd`).
- Destructive UI guards must normalize Unicode apostrophes (`U+2019`/`U+2018` — AppKit `Common.strings` ships `Don’t Save`, not ASCII `'`) and alias modifiers (`meta`/`super` map to `.maskCommand` in `KeyMap.parseCombo`) (evidence: `Policy.swift:468-484`, `5bb9edd`).
- In Swift 64-bit, `Double(Int.max)` rounds up to `2^63` (`9223372036854775808.0`), so `d <= Double(Int.max)` traps in `Int(rounded)`; use `Int(exactly: rounded)` with strict `d < 9223372036854775808.0`, and strip `\x1F` delimiter bytes from untrusted page titles while placing numeric IDs/URLs first (evidence: `ChromeBridge.swift:315,1911,2359`, `5bb9edd`).

## What worked / what did not

- **Zero-focus `cu_chrome(upload_file)` + persistent `tab_id`:** drove 4 parallel Chrome demo windows and published a 5-post X video thread + scheduled LinkedIn video post without stealing cursor/keyboard focus; inactive background tabs still throttle `<video>` metadata decode until `focus_tab(..., background: true)` activates them inside their window (evidence: `quad-demo.mp4` shoot + live X/LinkedIn publishes).
