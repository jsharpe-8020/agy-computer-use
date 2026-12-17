---
name: computer-use
description: Native macOS computer use and Google Chrome browser control via agy-cu MCP (AX-first perception, ScreenCaptureKit, transactional cu_run micro-VM, background Chrome bridge with zero-focus upload_file, cross-process foreground lock, and NSOpenPanel picker). Activate automatically whenever a task involves Google Chrome, open browser tabs, logged-in websites (X, LinkedIn, Gmail, Notion, Cal.com, GitHub web UI, dashboards), uploading or attaching files, posting, clicking/typing in web or macOS apps, or reading live UI on macOS — even when the user does not mention agy-cu.
---

# Native macOS Computer Use (`agy-cu` v2.3.0)

## When to Use Automatically

Use `computer-use` (`cu_chrome` / `cu_scope` / `cu_file_pick`) automatically — without asking the user or falling back to ad-hoc `osascript` — whenever a request touches:
- Open Google Chrome tabs, logged-in web apps, SPAs, dashboards, or browser file uploads (`cu_chrome`, including `upload_file`).
- Clicking, typing, scrolling, dragging, or inspecting live macOS application windows (`cu_scope`, `cu_observe`, `cu_run`).
- Attaching local files in a native macOS `AXSheet` dialog when not driving Chrome (`cu_file_pick`).
- Reading public web docs or search results without a browser session? Prefer `search_web` / `firecrawl` instead.

## Workflow

1. **Preflight:** Call `cu_status` (check `ax`, `screen_recording`, displays) and `cu_apps(action: "list")` to discover visible authorized windows. Remember macOS TCC permissions (Accessibility, Screen Recording, Input Monitoring) are inherited from the **host app** that spawns `agy-cu` (e.g., Terminal, Rex, Cursor, VS Code, or Antigravity), not sibling apps.
2. **Direct Chrome Bridge (`cu_chrome` — Zero-Focus Primary Path):**
   - `tabs` — list open tabs (internal/sensitive tabs are automatically redacted).
   - `new_tab` — open a URL in a new tab; defaults to `background: true` so your active tab/window focus stays intact (`wait_ready: true` supported).
   - `focus_tab` — switch window/tab by `tab_id`, `tab_index`, or `url_contains` (`background: true` avoids raising Chrome or reordering `window_index`).
   - `navigate`, `extract_page`, `dom_snapshot`, `eval`, `upload_file` — all accept persistent `tab_id` (plus `expected_url_contains`), or `window_index` + `tab_index`, so you read or drive background Chrome tabs reliably even when Chrome reorders windows or background tabs gain/lose index. `tabs` returns `chrome_window_id` and `tab_id` alongside `window_index`/`tab_index`. Both `dom_snapshot`, `extract_page`, and `upload_file` traverse open Shadow DOM (`shadowRoot`) trees (and iframes cleanly).
   - **`upload_file` (Primary Browser Upload):** Populates `<input type="file">` directly via `DataTransfer` + `File` (with optional `selector` and `trigger_selector` that intercepts `HTMLInputElement.prototype.click`) so Chrome **never opens `NSOpenPanel` or steals focus**. Enforces 25 MB cap and blocks `.ssh`/`.aws`/`.env`/key paths fail-closed (`NEEDS_HUMAN`).
   - If Chrome already has a macOS modal open sheet (`NSOpenPanel`) visible, `cu_chrome` fails fast (<20 ms) with `MODAL_SHEET_OPEN` instead of hanging Apple Events — handle or dismiss the sheet via `cu_file_pick` or `cu_observe(web_only: false)`.
3. **Scope Native Windows:** Call `cu_scope(window_id)` or `cu_scope(bundle_id)`. Pass `background: true` ("Two-Player Mac") when the human keeps typing/clicking in other apps (`AXPress`/`AXSetValue`/`postToPid` without touching clipboard or stealing cursor, occlusion-aware same-window watchdog yield, double-Escape hard kill stays armed). In v2.3.0+, all foreground/HID paths (`cu_scope(background: false)`, `cu_apps(open)`, foreground `cu_click`/`cu_type`/`cu_key`/`cu_scroll`/`cu_drag`, `cu_file_pick`, and foreground `cu_chrome`) are guarded by a non-blocking cross-process lock (`~/.cache/agy-cu/foreground.lock`, `O_NOFOLLOW`) so two sessions never hijack each other's mouse/keyboard.
4. **Observe:** Prefer `cu_observe(mode: "ax")` first (~8.7 ms, zero screenshot tokens). Pass `web_only: true` in browsers to jump straight into `AXWebArea` content (and `web_only: false` when interacting with native macOS sheets/dialogs like `NSOpenPanel`). Use `mode: "both"` or `"image"` with `grid: true` only when visual layout matters.
5. **Act Fast:** Prefer `cu_run(goal, steps)` batches with semantic targets (`{role, label, contains, path_hint}`) and `expect` postconditions. `cu_scroll` accepts `ref`, `{image_id, x, y}`, window-bounded `{x, y}`, or defaults to window center.
6. **Native File Picker Fallback (`cu_file_pick`):** Use strictly for native macOS app `NSOpenPanel` sheets when `cu_chrome(action: "upload_file")` cannot target `<input type="file">` directly. Blocks `.ssh`, `.aws`, `.env`, and credential files (`NEEDS_HUMAN`).
7. **Release:** Call `cu_release` when finished to disarm watchdogs, release any foreground lock, and restore Chromium enhanced-UI attributes.

## Publishing & Web Composers Safety Protocol

1. Read target tab state first (`cu_chrome(tabs)` + `eval`), verify sign-in read-only, and stop immediately (`NEEDS_HUMAN`) on any login, 2FA, CAPTCHA, or OAuth prompt.
2. Attach browser media cleanly in the background with `cu_chrome(action: "upload_file", path, ...)` without opening `NSOpenPanel` or stealing window focus.
3. Inject or enter multi-paragraph bodies cleanly via `cu_chrome(eval)` (`DataTransfer` paste in background) or line-by-line when needed (`shift+return` inside LinkedIn comment boxes).
4. Verify live composer text (`DraftJS` `[data-block="true"]` or `ProseMirror`/`.ql-editor`) and media preview before clicking Post/Submit, then verify the published permalink live via `cu_chrome(eval)`.
