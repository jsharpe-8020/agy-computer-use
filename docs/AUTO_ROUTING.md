# Automatic Browser & Desktop Routing (`agy-cu`)

Most people install an MCP server, test it once, and then have to keep typing *"use agy-cu"* because the agent defaults to headless shell scripts, web-fetch fallbacks, or another browser tool.

To make your coding agent **automatically** use `agy-cu` for live Chrome tabs, logged-in web apps, file uploads, and native macOS apps without ever typing `agy-cu`, two pieces matter:

1. **Intent-Driven Skill Trigger** — Bundled in [`plugin/skills/computer-use/SKILL.md`](../plugin/skills/computer-use/SKILL.md) (and installed automatically by `make install` for Antigravity). Its description matches *what the user wants* (open tabs, Chrome, logged-in X/LinkedIn/Gmail/Cal.com/dashboards, file pickers, macOS UI) instead of waiting for the user to name `agy-cu`.
2. **Short Global Routing Rule** — A 5-line instruction in your agent's global rules file so it always picks the right tool on its own.

---

## Global Rule Snippets

### Antigravity (`~/.gemini/GEMINI.md`)

```markdown
## Automatic Browser & Desktop Routing (`agy-cu` First)

Use `computer-use` (`cu_chrome`, `cu_scope`, `cu_observe`, `cu_file_pick`, `cu_run`) automatically — even when `agy-cu` is not named — whenever a task involves Google Chrome, open browser tabs, logged-in websites, posting/uploading, UI checks, or native macOS apps:
- **Public web docs/search (no login needed):** `search_web` / URL fetch tools.
- **Open Chrome tabs, SPAs, logged-in apps, UI interaction, file uploads, macOS apps:** `computer-use` (`cu_chrome` with `window_index` + `tab_index`, `cu_scope(..., background: true)` for Two-Player Mac coexistence, `cu_file_pick` for open sheets).
- **Hard stops:** Never post externally without explicit approval; never enter passwords, solve CAPTCHAs/2FA, or approve new OAuth prompts.
```

### Claude Code (`~/.claude/CLAUDE.md`)

```markdown
## macOS GUI & Chrome Coexistence (`agy-cu`)
- When working on macOS GUI apps or open Chrome windows/tabs and the user keeps working up front, prefer the `computer-use` MCP server (`cu_scope(background: true)` / `cu_chrome` with `window_index` and `tab_index` / `cu_file_pick` for `AXSheet` uploads) rather than ad-hoc `osascript`.
```

### Cursor (`.cursor/rules/agy-cu.mdc`) or Codex (`AGENTS.md`)

```markdown
For any task involving live Chrome tabs, logged-in web workflows, NSOpenPanel file uploads, or native macOS UI control, call `computer-use` MCP (`cu_chrome`, `cu_scope`, `cu_observe`, `cu_file_pick`, `cu_run`) automatically instead of writing raw AppleScript.
```

---

## Avoid Duplicate MCP Server Registrations

If Antigravity loads a plugin's `mcp_config.json` **and** you also added `"computer-use"` inside `~/.gemini/config/mcp_config.json`, the host spawns two `agy-cu` instances (sometimes caching a partial alias like `computer-use_computer-use`).

- Keep `"computer-use"` in **one place only** (for Antigravity, let `~/.gemini/config/plugins/computer-use/mcp_config.json` own it; `make install` automatically checks for and offers/cleans duplicates).
- After updating `mcp_config.json` or running `make install`, restart or start a fresh agent session so all **14 MCP tools** (including `cu_chrome` and `cu_file_pick`) load in `tools/list`.

---

## macOS Permissions (TCC Parent-Process Inheritance)

`agy-cu` is a native Swift binary launched by your terminal or IDE. On macOS, **TCC permissions are granted to the launching host app**, not sibling apps:

| If you run `agy-cu` from | Enable in System Settings -> Privacy & Security |
|---|---|
| Antigravity Desktop / CLI | Grant Accessibility, Screen Recording, Input Monitoring to your **host app** (e.g., Antigravity, Rex, Terminal, iTerm2, Ghostty, Cursor, VS Code) |
| Chrome Apple Events (`cu_chrome`) | In Google Chrome menu bar: **View -> Developer -> Allow JavaScript from Apple Events**, plus Automation permission for Google Chrome under your host app |

Run `cu_status` anytime to confirm `"ax": true`, `"screen_recording": true`, `"event_tap_active": true`, and `"tier": "ax+vision+capture"`.
