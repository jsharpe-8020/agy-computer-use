# Learnings: agy-computer-use

Durable facts, one line each, with the evidence that established them.

## Domain

- AppleScript `integer` values above `536870911` (`2^29 - 1`) overflow to `real` (`5.36870912E+8`), so Chrome tab/window IDs must be compared as `((id of tItem) as text)` in AppleScript (evidence: `ChromeBridge.swift`, `c17eca4`, live Chrome 64-bit `tab_id` `1012617036`).
- Substring JS and `.env` guards need canonical normalization before matching: JS comments (`document/**/.cookie`), `\u0063` escapes, `"coo"+"kie"`, comma-indirect `(0, fetch)(...)`, and mixed `.env.example` + `.env` titles bypassed string-only checks until normalized (evidence: `0a9d2fd`, `ChromeBridge.swift`, `Policy.swift`).

## Environment and tooling

- `ChromeBridge.evalWrapperJS` wraps caller JS inside `(() => { return ( <js> ); })()`, so uninvoked arrows `() => ...` return a function object that `JSON.stringify` drops; pass expressions or invoked IIFEs `(() => { ... })()` (evidence: `ChromeBridge.swift:910-916`).
- `ForegroundLock` tests must use `/private/tmp` (macOS `/tmp` is a symlink rejected by `O_NOFOLLOW` parent checks), and unscoped or failing foreground `cu_chrome` / `cu_apps(open)` calls must release `foregroundLock` in `defer` (evidence: `Session.swift:370-375,1350-1358`, `0a9d2fd`).
- Running `swift run --package-path <repo> -c release agy-cu-tests` from outside the repo fails 1 test because `plugin/plugin.json` resolves against CWD (evidence: `Sources/agy-cu-tests/main.swift:1055`).

## What worked / what did not

- **Zero-focus `cu_chrome(upload_file)` + persistent `tab_id`:** drove 4 parallel Chrome demo windows and published a 5-post X video thread + scheduled LinkedIn video post without stealing cursor/keyboard focus; inactive background tabs still throttle `<video>` metadata decode until `focus_tab(..., background: true)` activates them inside their window (evidence: `quad-demo.mp4` shoot + live X/LinkedIn publishes).
