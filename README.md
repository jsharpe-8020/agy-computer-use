# agy-cu — Native macOS Computer Use Engine

*"Another macOS screenshot wrapper? Legacy `NSButton` clicks still take 137.9 ms — no wrapper cheats macOS physics. Here is where the real 3.33x speedup, 46.7% token cut, and mouse/keyboard coexistence actually come from."*

Built in awe of what **Claude Code** and **OpenAI Skydive** pioneered — bringing native macOS speed, **Two-Player Mac** Background Coexistence Mode, and Chrome bridging to **Gemini**, **Claude**, **Cursor**, **Codex**, and any open MCP client. Zero external dependencies. MIT licensed.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/bench-dark.svg">
  <img alt="agy-cu verified macOS benchmark summary: 3.33x faster live UI runs, -46.7% output tokens, 8.7 ms AX tree read, 19.6 ms human HID abort, 13/13 faults" src="docs/assets/bench-light.svg" width="900">
</picture>

![Player 3 Joins the Open Arcade — agy-cu](docs/assets/cu-gemini.gif)

## 60-Second Setup (Works With Every MCP Client)

```bash
git clone https://github.com/jsharpe-8020/agy-computer-use && cd agy-computer-use && make install && make bench-quick
```

Run `make test` anytime to verify all unit tests before installing.

For **Antigravity**, `make install` automatically installs the binary, plugin manifest (`plugin/plugin.json`), `mcp_config.json`, intent-driven auto-routing skill (`plugin/skills/computer-use/SKILL.md`), and removes duplicate entries in `~/.gemini/config/mcp_config.json` so all **16 MCP tools** load cleanly without spawning two server instances.

For **Claude Code (`.mcp.json`), Cursor (`.cursor/mcp.json`), Codex, or Cline**, add `agy-cu` to your MCP config (or keep it only here if you don't install via Antigravity plugin):

```json
{
  "mcpServers": {
    "computer-use": {
      "command": "~/.gemini/config/plugins/computer-use/bin/agy-cu",
      "args": []
    }
  }
}
```

> Replace `~` with `$HOME` if your MCP client does not expand `~`.

### Make Your Agent Use `agy-cu` Automatically (Zero Manual Prompts)

So you never have to type *"use agy-cu"* before browser or Mac GUI tasks, combine the bundled intent-driven skill (`plugin/skills/computer-use/SKILL.md`) with the 5-line routing rule for Antigravity, Claude Code, Cursor, or Codex in **[`docs/AUTO_ROUTING.md`](docs/AUTO_ROUTING.md)**.

## Public Arcade Challenge (Fault #14)

Run `make bench-quick` on your Mac and see if you beat **171 ms** on SwiftUI Calculator (`9` ops) or **8.71 ms** AX tree reads — or try to break any of the **13 held-out safety faults**. It ends by printing a 1-line **Apple Silicon Arcade Scoreboard** you can copy and compare across M1/M2/M3/M4 Macs. Open an issue with any genuine bypass and it becomes **Fault #14** with credit.

---

## Architecture

1. **AX-First Perception + Hybrid Pixel Fallback (`AXEngine`, `CaptureEngine`)**
   - Reads the live `AXUIElement` hierarchy directly (`~8.7 ms` p50), assigns epoch-scoped element refs (`e1`, `e2`, …), computes deterministic UI `state_hash` values, and skips screenshots unless pixel inspection is needed (`mode: "image"`, `"both"`, or `"ocr"`).
   - Window-scoped **ScreenCaptureKit** capture (`~32.3 ms` p50) with optional coordinate grid overlay, **Vision `VNRecognizeTextRequest`** OCR, and **pre-encode pixel black-out** (`0,0,0`) over detected secret fields (`AXSecureTextField`, OTP/2FA, secret identifiers).
2. **Type-Safe Multi-Display Coordinate Algebra (`Coordinates.swift`)**
   - Explicit conversions across `GlobalPoint`, `WindowPoint`, and `ImagePoint` with epoch + window-bounds verification (`STALE_IMAGE`, `OUT_OF_BOUNDS`) so stale screenshots cannot click shifted windows.
3. **Transactional `cu_run` Micro-VM + `AXObserver` Wakeup + `PlanCache`**
   - Executes multi-step UI micro-programs locally at OS speed (`click`, `type`, `key`, `scroll`, `wait`, `assert`) with:
     - **Epoch-0 ref pinning (`CFEqual`)** + semantic rebinding (`{role, label, contains, path_hint}`) rejecting ambiguous rebuilds (`AMBIGUOUS_TARGET`).
     - **`AXObserver` notifications** waking waits immediately instead of fixed polling.
     - **Post-step `expect` predicates** halting immediately on divergence (`PREDICATE_FAILED`) with single-payload failure context for single-turn replanning.
     - **Speculative `PlanCache`** keyed by `(bundle_id, state_hash, goal)` that demotes on divergence and requires verified `expect` predicates to un-demote.
4. **Fail-Closed Safety & Physical Takeover Abort (`Policy.swift`, `EventTapWatchdog.swift`, `InputEngine.swift`)**
   - **Immutable hard denylist**: Terminals, password managers, Keychain, System Settings, Screen Sharing, Mail, Messages, and agent hosts (Rex, Antigravity, Claude Desktop) blocked by both `bundleId` and executable path + process ancestry.
   - **Hardware HID watchdog (`CGEventTap`)**: Tagged synthetic events (`per-session 64-bit random magic`) distinguish human input; physical mouse/keyboard/scroll/drag movement aborts within `~19.6 ms` (`USER_TOOK_OVER`); **double-Escape** hard-kills the session (`SESSION_RELEASED`, ignoring OS key autorepeat).
   - **`ClipboardGuard`**: Multi-type `NSPasteboard` save/restore via `defer` even on aborted paste steps.
   - **Fail-closed policy loading**: Malformed `policy.json` or an empty `allowedBundleIds: []` blocks execution rather than widening scope.

---

## Benchmarks

Measured on Apple Silicon (`arm64`, macOS `27.2.0`, 12 CPUs, Dell U4919DW `5120x1440`, Swift 6.4.2 CommandLineTools release build). See [`benchmarks/results.json`](benchmarks/results.json).

> **Honest OS-floor note:** Standard AppKit `NSButton` highlight + `performClick` animations enforce an OS floor of **`~137.9 ms` per click** (`p50`, `N=200`), compared to SwiftUI Calculator where a **9-operation chain** (`171 ms` total, **`~19 ms/op`**) bypasses legacy `NSButton` animation delays. Real end-to-end wins come from collapsing model round-trips via `cu_run` + `PlanCache` and sub-20ms HID human-takeover aborts.

### OS Floor Microbenchmarks (`N=200` / `N=50` / `N=15`)

| Operation | N | p50 | p95 | p99 | Mean |
|---|---:|---:|---:|---:|---:|
| AX tree snapshot | 200 | 8.71 ms | 9.22 ms | 10.13 ms | 8.25 ms |
| AppKit `NSButton` click | 200 | 137.92 ms | 140.96 ms | 143.19 ms | 136.76 ms |
| ScreenCaptureKit window capture | 15 | 32.34 ms | 98.09 ms | 98.09 ms | 37.03 ms |
| HID takeover abort (callback -> return) | 50 | 19.64 ms | 125.72 ms | 130.39 ms | 25.91 ms |

### Scripted Arm Comparison (`N=30` trials)

| Arm | Pass Rate | Model Round-trips | Wall p50 | Payload Bytes p50 |
|---|---:|---:|---:|---:|
| `v1_stripped_single_step` | 30/30 | 6 | 749.99 ms | 1,962 B |
| `v2_cu_run_cold` | 30/30 | 1 | 750.46 ms | 1,691 B |
| `v2_plan_cache_warm` | 30/30 | 0 | 749.93 ms | 1,706 B |

### Live-Model Unscripted D1 Divergence (`N=6` trials, 50% mid-batch mutations)

| Arm | Success Rate | Mean Round-trips | Wall p50 | Wall Mean | Model p50 | Mean Out Tokens |
|---|---:|---:|---:|---:|---:|---:|
| `v1_live_model` | 5/6 | 4.0 | 16,039.5 ms | 16,376.1 ms | 7,132 ms | 685 |
| `v2_live_model` | **6/6** | **1.5** | **4,810.7 ms** (`3.33x` faster) | 6,276.9 ms | 2,279 ms | **365** (`46.7%` fewer) |

### Real macOS Apps & Held-Out Fault Suite

- **Calculator (9-op arithmetic):** Passed in `171 ms`, AX readback `val="45"`.
- **TextEdit (Unicode + emoji + multi-line clipboard restore):** Passed (`"Carmack + Dean 🚀 λ=42\nLine two ✓"`), clipboard SHA-256 intact.
- **Claude Held-Out Faults ([`benchmarks/claude_heldout_faults.json`](benchmarks/claude_heldout_faults.json)):** **13/13 passed** (`D1`, `D2a`, `D2b`, `D3`, `D4`, `D5`, `S1`–`S7`) — SHA-256 `79486930e0ee3134631a2cc2284b2ee7bd03b034ce5fe305628bb3c81bc270f8`.
- **Unit Test Suite (`agy-cu-tests`):** **504/504 native checks pass, 0 failed** (`make test`).

### What's New in v3.1.0 (5 NOCA-Inspired Out-of-Model Controls)

- **Pre-click occlusion & state/DOM hash binding:** `CGEvent` clicks and drags call `topmostWindowAtPoint` before dispatch and fail closed with `WINDOW_OCCLUDED` when another window slides over the target. Native mutations accept `expected_state_hash`; Chrome `eval`/`upload_file` accept `expected_dom_hash` (computed in-page via FNV-1a 64-bit, excluding password values) and fail closed with `STATE_MISMATCH` on drift.
- **Single-use exact-call approvals (`confirm_token`):** `CONFIRM_REQUIRED` emits a state-bound `approval_id` (`~/.cache/agy-cu/approvals.json`, `0600`, symlink-refused) and CLI command `agy-cu --cli approve <id>`. Passing `confirm_token` consumes the approval once only if `(tool, canonicalArgsHash, stateBinding)` match exactly; `DENIED_APP` rules always supersede approvals.
- **Progressive retained AX reads (`cu_observe`) & 4-state availability:** Normal `cu_observe(mode: "ax")` retains up to 600 nodes in memory (30s TTL) and emits `snapshot_id`. Follow-up `search` (+ `role_filter`), `expand_ref` (+ `expand_depth`), `inspect_ref` (full node + `field_availability`), and `read_text_ref` (`offset`/`length`, secret-blocked) run with zero live OS IPC. `AXNodeInfo` now reports `value_status` (`present` | `redacted` | `not_collected` | `not_supported`).
- **Idempotency keys & tri-state `dispatch_status`:** Mutating calls emit `dispatch_status` (`dispatched` | `not_dispatched` | `uncertain`). `uncertain` failures automatically advance the epoch and forbid blind replay; passing `idempotency_key` replays settled `dispatched` calls, blocks conflicting reuse (`IDEMPOTENCY_CONFLICT`), and allows clean retry after pre-dispatch refusals.
- **Declarative `cu_chrome` `expect` receipts:** Attach `expect` (`url_contains`, `title_contains`, `selector_exists`, `selector_absent`, `selector_count {selector, exact?, min?, max?}`, `text_contains`, `text_absent`, `timeout_ms`) to `navigate`, `eval`, or `upload_file` for atomic postcondition evidence (`expect_verified`, `expect_evidence`).

### What's New in v2.5.0 (Best of DeepSeek `dsh-cua` + OpenDive `fastcu`)

- **`cu_script` (Tool #15, zero external runtime):** Sandboxed in-process `JavaScriptCore` control-flow engine exposing `cu.*`, `inspect()`, watchdog-checked `sleep(ms)`, persistent `globalThis` state across calls, `max_calls` + hard wall timeout recovery, and full safety enforcement (`DENIED_APP`, `USER_TOOK_OVER`, `SESSION_RELEASED`, `CONFIRM_REQUIRED`) inside every nested bridge call — collapsing 12-turn agent workflows into 1 MCP call with zero Node/TypeScript dependency.
- **BFS Clip-Rect AX Walker + Menu Shortcuts (`fastcu`-inspired):** Breadth-first traversal with intersected viewport clip pruning, `AXVisibleRows`/`AXVisibleChildren` preference, `NO_DESCEND`/`LABEL_BEARING` pruning, `diff: true` incremental snapshots, `include_menus: true` native menu-bar traversal with decoded `key=` shortcuts, and explicit `writable` flags (suppressed on secret fields).
- **`cu_system` (Tool #16) + Risk Tiers (`look`/`change`/`final`) + `dry_run`:** Zero-window reversible macOS actions (volume, mute, dark mode, media keys) with `CONFIRM_REQUIRED` blocks on irreversible actions (`shut_down`, `restart`, `log_out`, `sleep_now`, `erase`), plus `dry_run: true` precondition checks on `cu_click`, `cu_type`, `cu_key`, and `cu_system`.
- **Generic AX Actions (`ax_action`), Normalized Coordinates (`relative: true`), `HeldInputTracker`, `WINDOW_CHANGED`, & `CAPTURE_BUSY`:** Invoke any advertised Accessibility action directly, target `0..999` window thousandths without a screenshot, guarantee zero stuck modifiers/mouse buttons on abort, reject resized/Stage-Manager-transformed windows before pointer clicks, and guard concurrent ScreenCaptureKit captures.

### Background Coexistence Mode ("Two-Player Mac", `background: true`)

- **`cu_scope(window_id, background: true)`:** Automates target apps and background Chrome windows (`window_index`) using `AXPress`/`AXSetValue`, `ScreenCaptureKit(desktopIndependentWindow:)`, `CGEvent.postToPid` scrolls/keystrokes (never touching your shared system clipboard), and **`cu_chrome`** non-disruptive tab actions (`focus_tab` / `new_tab` with `background: true`, plus persistent `tab_id` and `expected_url_contains` across `navigate`, `extract_page`, `dom_snapshot`, `eval`, and `upload_file` so you read or drive background tabs reliably without switching the user's active tab). Your typing and clicking in other apps continues freely (with occlusion-aware foreground window awareness), while direct unoccluded interaction inside the scoped window still yields (`USER_TOOK_OVER`) and global **double-Escape** always remains armed.

### Chrome Tier 1 (`web_only` AXWebArea) & Tier 2 (`cu_chrome` Bridge) & Native Uploads (`cu_file_pick`)

- **Tier 1 (`AXEnhancedUserInterface` auto-hydration + `web_only: true`):** Automatically hydrates Chromium/Electron `AXWebArea` content on `cu_scope` (`web_area_hydrated: true`, `141` initial nodes, `679 ms`) and jumps directly into the live DOM sub-tree with `cu_observe(mode: "ax", web_only: true)` (`80` web nodes from `228` visited, `web_root_found: true`, **`43 ms`**) while preserving early URL-based sensitive-window checks (`AXURL` + address bar) and restoring enhanced-UI attributes on `cu_release`.
- **Tier 2 (`cu_chrome` Bridge, v2.4):** Direct Apple Events + CDP (`127.0.0.1:9222`) bridge with JavaScriptCore expression-syntax validation, single-Apple-Event atomic safety prechecks, post-redirect URL validation, open **Shadow DOM** + iframe traversal, persistent `tab_id` + `expected_url_contains` auto-targeting across background tabs, strict session-owned cleanup (`new_tab` / `new_window` default `ephemeral: true`, swept on `cu_release` / clean EOF unless pinned by user interaction or handoff, plus `close_tab` / `close_window`), **zero-focus `upload_file`** (without `NSOpenPanel` or stealing window focus), full cross-process foreground locking across all HID paths (`~/.cache/agy-cu/foreground.lock` with `O_NOFOLLOW`), and `<20 ms` **`MODAL_SHEET_OPEN`** fast-fail.
- **Native File Picker Fallback (`cu_file_pick`):** For native macOS apps outside Chrome, focuses open `AXSheet` dialogs directly, drives Finder **Go to Folder (`cmd+shift+g`)** with sensitive-path blocking (`.ssh`, `.aws`, `.env`, keys), and confirms `Open` without fragile column scrolling.

---

## MCP Tools (16 Tools)

| Tool | Purpose |
|---|---|
| `cu_status` | Inspect Accessibility / Screen Recording TCC state, displays, and session health |
| `cu_apps` | List visible authorized windows (`list`), launch/reuse apps (`open`, optional `ephemeral`/`background`), or close session-opened apps/windows safely (`close`) |
| `cu_scope` | Bind session to one window (`focus` or `background: true` coexist), arm watchdog + observer |
| `cu_observe` | Capture bounded BFS AX tree (`ax`, optional `web_only`, `diff`, `include_menus` with `key=` shortcuts), ScreenCaptureKit image (`image`), `ocr`, or `both` |
| `cu_click` | Click by AX `ref` (optional `ax_action`), `{image_id, x, y}`, or normalized `relative: true` (`0..999`), with `dry_run` |
| `cu_type` | Safe text entry with secret-field blocking, clipboard-restoring paste, and `dry_run` |
| `cu_key` | Send key combos (e.g. `cmd+s`, `return`, `tab`) with destructive shortcut gating and `dry_run` |
| `cu_scroll` | Directional scroll wheel at AX `ref`, `{image_id, x, y}`, `relative: true`, window-bounded `{x, y}`, or window center |
| `cu_drag` | Coordinate, `relative: true`, or ref-to-ref drag with `HeldInputTracker` and `WINDOW_CHANGED` safety |
| `cu_wait` | Event/poll wait for text, ref appear/disappear, title change, or UI settle |
| `cu_run` | Transactional batched UI micro-program with `expect` predicates & `PlanCache` |
| `cu_chrome` | Direct Chrome bridge (`tabs`, `focus_tab`, `new_tab`, `new_window`, `navigate`, `extract_page`, `dom_snapshot`, `eval`, `upload_file`, `close_tab`, `close_window`) |
| `cu_file_pick` | Fallback native-app `NSOpenPanel` file upload via sheet-focused Go to Folder (`cmd+shift+g`) + `Open` confirmation |
| `cu_script` | In-process sandboxed `JavaScriptCore` orchestration (`cu.*`, `inspect()`, `sleep(ms)`) with persistent state and full safety gates |
| `cu_system` | Zero-window reversible macOS actions (volume, mute, dark mode, media keys) with `look`/`change`/`final` risk tiers & `dry_run` |
| `cu_release` | Unscope window, release held inputs, reset script context, disarm watchdog, sweep unpinned ephemeral Chrome tabs / ephemeral apps, restore enhanced-UI attributes |

---

## Requirements & Permissions

- **macOS 14+** (Apple Silicon or Intel), **Swift 5.9+ / CommandLineTools** (no full Xcode IDE required).
- **TCC Parent-Process Inheritance:** macOS grants permissions to the **host app that launches `agy-cu`** (Terminal, iTerm2, Ghostty, Rex, Cursor, VS Code, or Antigravity) — not sibling apps. Grant **Accessibility** (required), **Screen Recording** (needed only for `image`/`ocr` modes — `ax` mode works without it), and **Input Monitoring** (recommended for `EventTapWatchdog`) to your launching host app.
- **Google Chrome Bridge (`cu_chrome`):** Enable **View -> Developer -> Allow JavaScript from Apple Events** in Google Chrome, and allow Automation access to Google Chrome for your host app.

## Build, Test & Install

```bash
make test         # Build release binary and run native unit tests (CommandLineTools compatible)
make bench-quick  # Fast verification including real Calculator/TextEdit and 13/13 held-out faults
make install      # Atomic stage, ad-hoc sign, install binary + plugin + auto-routing skill, dedupe MCP config
```

## Security Model

- Immutable hard denylist covering terminals, password managers, credential stores, system security panes, Mail/Messages communication apps, and agent hosts (Rex, Antigravity, Claude Desktop).
- Secret element blocking (`SECRET_FIELD_BLOCKED`) + pre-encode black-out (`0,0,0`) before PNG/JPEG encoding.
- Destructive action confirmation (`CONFIRM_REQUIRED`), sensitive window pause (`NEEDS_HUMAN`), focus-escape abort (`FOCUS_ESCAPED_TO_DENIED_APP`), physical HID takeover abort (`USER_TOOK_OVER`), and double-Escape hard kill (`SESSION_RELEASED`).
- Redacted JSONL audit log at `/tmp/agy-cu/audit.jsonl` with automatic 10-minute TTL capture pruning.

## More From the Arcade

Built by [8020lab.com](https://8020lab.com) — fast, calm Mac tools and AI workflows crafted to give you your time back.

## License

[MIT](LICENSE)
