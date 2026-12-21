---
name: computer-use
description: Native macOS computer use and Google Chrome browser control via agy-cu MCP (AX-first perception, ScreenCaptureKit, transactional cu_run micro-VM, background Chrome bridge with zero-focus upload_file, cross-process foreground lock, and NSOpenPanel picker). Activate automatically whenever a task involves Google Chrome, open browser tabs, logged-in websites (X, LinkedIn, Gmail, Notion, Cal.com, GitHub web UI, dashboards), uploading or attaching files, posting, clicking/typing in web or macOS apps, or reading live UI on macOS — even when the user does not mention agy-cu.
---

# Native macOS Computer Use (`agy-cu` v3.1.0)

## When to Use Automatically

Use `computer-use` (`cu_chrome` / `cu_scope` / `cu_file_pick`) automatically — without asking the user or falling back to ad-hoc `osascript` — whenever a request touches:
- Open Google Chrome tabs, logged-in web apps, SPAs, dashboards, or browser file uploads (`cu_chrome`, including `upload_file`).
- Clicking, typing, scrolling, dragging, or inspecting live macOS application windows (`cu_scope`, `cu_observe`, `cu_run`).
- Attaching local files in a native macOS `AXSheet` dialog when not driving Chrome (`cu_file_pick`).
- Reading public web docs or search results without a browser session? Prefer `search_web` / `firecrawl` instead.

## Workflow

1. **Preflight:** Call `cu_status` (check `ax`, `screen_recording`, displays) and `cu_apps(action: "list")` to discover visible authorized windows. Remember macOS TCC permissions (Accessibility, Screen Recording, Input Monitoring) are inherited from the **host app** that spawns `agy-cu` (e.g., Terminal, Rex, Cursor, VS Code, or Antigravity), not sibling apps.
   - Use `cu_apps(action: "open", background: true, ephemeral: true)` when launching a temporary helper app strictly for a job without stealing keyboard focus; use `cu_apps(action: "close")` (with `scope: "auto" | "window" | "app"`) or `cu_release(close_apps: true)` when done. Unsaved changes (`AXDocumentEdited` / open `AXSheet`) and pre-existing user apps/windows are never closed or force-terminated.
2. **Direct Chrome Bridge (`cu_chrome` — Zero-Focus Primary Path):**
   - `tabs` — list open tabs (internal/sensitive tabs are automatically redacted).
   - `new_tab` / `new_window` — open a URL in a background tab or dedicated window (`background: true` default, `wait_ready: true` supported). Both default to `ephemeral: true` so scratch tabs/windows auto-close cleanly on `cu_release()`, MCP exit/signal (`SIGTERM`/`SIGINT`/`SIGHUP`), or idle TTL (`AGY_CU_TAB_IDLE_TTL_SEC`, default `600`s, `0` disables); pass `ephemeral: false` or `keep_open: true` when staging a page for the human to review.
   - `close_tab` / `close_window` — close only session-owned tabs (`close_tab` defaults to the most recent owned tab when `tab_id` is omitted, keeping user-added sibling tabs intact) unless `allow_unowned: true` is explicitly passed.
   - `focus_tab` — switch window/tab by `tab_id`, `tab_index`, or `url_contains` (`background: true` avoids raising Chrome or reordering `window_index`).
   - `navigate`, `extract_page`, `dom_snapshot`, `eval`, `upload_file` — all accept persistent `tab_id` (plus `expected_url_contains`), or `window_index` + `tab_index`, and default to the session's most recent owned tab when indices are omitted so the human's active tab is never hijacked. Pass `close_after: true` on one-shot reads to close an owned unpinned ephemeral tab immediately after the action succeeds. Pass expressions or invoked IIFEs `(() => { ... })()` to `eval` (uninvoked arrows return no JSON result).
   - **`upload_file` (Primary Browser Upload):** Populates `<input type="file">` directly via `DataTransfer` + `File` (with optional `selector` and `trigger_selector` that intercepts `HTMLInputElement.prototype.click`) so Chrome **never opens `NSOpenPanel` or steals focus**. Enforces 25 MB cap and blocks `.ssh`/`.aws`/`.env`/key paths fail-closed (`NEEDS_HUMAN`).
   - If Chrome already has a macOS modal open sheet (`NSOpenPanel`) visible, `cu_chrome` fails fast (<20 ms) with `MODAL_SHEET_OPEN` instead of hanging Apple Events — wait/ask if the dialog is the human's, or handle via `cu_file_pick` / `cu_observe(web_only: false)`.
3. **Scope Native Windows:** Call `cu_scope(window_id)` or `cu_scope(bundle_id)`. Pass `background: true` ("Two-Player Mac") when the human keeps typing/clicking in other apps (`AXPress`/`AXSetValue`/`postToPid` without touching clipboard or stealing cursor, occlusion-aware same-window watchdog yield, double-Escape hard kill stays armed across both scoped and `cu_chrome` sessions). All foreground/HID paths are guarded by a non-blocking cross-process lock (`~/.cache/agy-cu/foreground.lock`, `O_NOFOLLOW`).
4. **Observe:** Prefer `cu_observe(mode: "ax")` first (zero screenshot tokens). Pass `web_only: true` in browsers to jump straight into `AXWebArea` content (and `web_only: false` when interacting with native macOS sheets/dialogs like `NSOpenPanel`). Use `mode: "both"` or `"image"` with `grid: true` only when visual layout matters.
5. **Act Fast:** Prefer `cu_run(goal, steps)` batches with semantic targets (`{role, label, contains, path_hint}`) and `expect` postconditions. `cu_scroll` accepts `ref`, `{image_id, x, y}`, window-bounded `{x, y}`, or defaults to window center.
6. **Native File Picker Fallback (`cu_file_pick`):** Use strictly for native macOS app `NSOpenPanel` sheets when `cu_chrome(action: "upload_file")` cannot target `<input type="file">` directly. Blocks `.ssh`, `.aws`, `.env`, and credential files (`NEEDS_HUMAN`).
7. **Release:** Call `cu_release` when finished to close unpinned ephemeral Chrome tabs (`close_chrome: true` default), optionally close ephemeral/owned apps (`close_apps`), disarm watchdogs, release any foreground lock, and restore Chromium enhanced-UI attributes. On `NEEDS_HUMAN`, `CONFIRM_REQUIRED`, `USER_TOOK_OVER`, or `Esc-Esc` hard kill, owned tabs/apps are automatically pinned so handoffs and user state are never closed.

## Publishing & Web Composers Safety Protocol

1. Read target tab state first (`cu_chrome(tabs)` + `eval`), verify sign-in read-only, and stop immediately (`NEEDS_HUMAN`) on any login, 2FA, CAPTCHA, or OAuth prompt.
2. Attach browser media cleanly in the background with `cu_chrome(action: "upload_file", path, ...)` without opening `NSOpenPanel` or stealing window focus.
3. Inject or enter multi-paragraph bodies cleanly via `cu_chrome(eval)` (`DataTransfer` paste in background) or line-by-line when needed (`shift+return` inside LinkedIn comment boxes). **LinkedIn `ProseMirror` trap:** NEVER paste `text/plain` `\n\n` alone into `div.tiptap.ProseMirror` (adjacent `<p>` nodes have zero vertical margin and collapse blank lines into one wall of text). Paste `text/html` with explicit `<p><br></p>` spacer paragraphs (or press real `Enter` twice between paragraphs), and keep each LinkedIn comment `<= 1,200` chars (submit disables above ~1,250 — pre-split longer lab notes verbatim).
4. Verify live composer text (`DraftJS` `[data-block="true"]` or `ProseMirror`/`.ql-editor` — asserting **`ed.querySelectorAll('p').length === 2 * N - 1`** for `N` LinkedIn paragraphs!) and media preview before clicking Post/Submit, then verify the published permalink live via `cu_chrome(eval)`.

## v3.1.0 Out-of-Model Controls (NOCA-Inspired)

- **Pre-click occlusion & state/DOM hash binding:** `CGEvent` clicks and drags fail closed with `WINDOW_OCCLUDED` when another window covers the target point. Bind native mutations with `expected_state_hash` and Chrome `eval`/`upload_file` with `expected_dom_hash` (from `dom_snapshot`); drift fails closed with `STATE_MISMATCH`.
- **Exact-call approvals (`confirm_token`):** `CONFIRM_REQUIRED` emits a single-use, state-bound `approval_id` and `approval_command` (`agy-cu --cli approve <approval_id>`). Run `--cli approvals` to inspect pending approvals and pass `confirm_token: <approval_id>` to execute the exact approved call once. Hard-denylist rules (`DENIED_APP`) always supersede approvals.
- **Progressive retained AX reads (`cu_observe`):** Normal `cu_observe(mode: "ax")` retains up to 600 nodes in memory (30s TTL) and returns `snapshot_id`. Follow up with zero-IPC `search` (+ `role_filter`), `expand_ref` (+ `expand_depth`), `inspect_ref` (full node + 4-state `field_availability`: `present`/`redacted`/`not_collected`/`not_supported`), or `read_text_ref` (`offset`, `length`).
- **Idempotency keys & tri-state `dispatch_status`:** Mutating calls return `dispatch_status` (`dispatched` | `not_dispatched` | `uncertain`). Never blindly retry `uncertain` failures (the epoch advances automatically so you observe first). Pass `idempotency_key` to replay settled `dispatched` calls safely and block duplicate `uncertain` or conflicting calls (`IDEMPOTENCY_CONFLICT`).
- **Declarative `cu_chrome` `expect` receipts:** Attach `expect` (`url_contains`, `title_contains`, `selector_exists`, `selector_absent`, `selector_count: {selector, exact?, min?, max?}`, `text_contains`, `text_absent`, `timeout_ms`) to `navigate`, `eval`, or `upload_file` for atomic postcondition verification (`expect_verified`, `expect_evidence`).
