#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLUGIN_DIR="$HOME/.gemini/config/plugins/computer-use"
BIN_DIR="$PLUGIN_DIR/bin"
SKILL_DIR="$PLUGIN_DIR/skills/computer-use"
MCP_CONFIG="$HOME/.gemini/config/mcp_config.json"

echo "Building agy-cu (release)..."
cd "$REPO_DIR"
swift build -c release

mkdir -p "$BIN_DIR" "$SKILL_DIR"
TMP_BIN="$BIN_DIR/agy-cu.tmp.$$"
cp "$REPO_DIR/.build/release/agy-cu" "$TMP_BIN"
chmod +x "$TMP_BIN"
codesign --force --sign - -i com.8020lab.agy-cu "$TMP_BIN"
mv -f "$TMP_BIN" "$BIN_DIR/agy-cu"

if [[ -f "$REPO_DIR/plugin/plugin.json" ]]; then
    cp "$REPO_DIR/plugin/plugin.json" "$PLUGIN_DIR/plugin.json"
fi

if [[ -f "$REPO_DIR/plugin/mcp_config.json.template" ]]; then
    python3 - "$REPO_DIR/plugin/mcp_config.json.template" "$PLUGIN_DIR/mcp_config.json" "$BIN_DIR/agy-cu" <<'PY'
import pathlib, sys
tpl = pathlib.Path(sys.argv[1]).read_text()
pathlib.Path(sys.argv[2]).write_text(tpl.replace("__AGY_CU_BIN__", sys.argv[3]))
PY
fi

if [[ -f "$REPO_DIR/plugin/skills/computer-use/SKILL.md" ]]; then
    cp "$REPO_DIR/plugin/skills/computer-use/SKILL.md" "$SKILL_DIR/SKILL.md"
fi

if [[ -f "$MCP_CONFIG" ]]; then
    python3 - "$MCP_CONFIG" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
try:
    data = json.loads(p.read_text())
except Exception as e:
    print(f"Warning: could not inspect {p} ({e})")
    sys.exit(0)
servers = data.get("mcpServers")
if isinstance(servers, dict) and "computer-use" in servers:
    del servers["computer-use"]
    p.write_text(json.dumps(data, indent=2) + "\n")
    print(f"Removed duplicate 'computer-use' entry from {p} (plugin owns ~/.gemini/config/plugins/computer-use/mcp_config.json).")
PY
fi

echo ""
echo "Installed agy-cu at $BIN_DIR/agy-cu"
echo "Installed plugin manifest + auto-routing skill in $PLUGIN_DIR"
echo ""
"$BIN_DIR/agy-cu" --cli status || true
echo ""
echo "Next steps for zero-prompt auto-routing & macOS permissions:"
echo "  1. macOS TCC permissions (Accessibility, Screen Recording, Input Monitoring) belong to"
echo "     the launching host app (e.g., Antigravity, Rex, Terminal, iTerm2, Ghostty, Cursor, VS Code)."
echo "  2. In Google Chrome, enable: View -> Developer -> Allow JavaScript from Apple Events."
echo "  3. Add the 4-line routing rule from docs/AUTO_ROUTING.md so your agent uses agy-cu automatically."
echo "  4. Restart / open a fresh agent session to load all 16 MCP tools (including cu_script, cu_system, cu_chrome & cu_file_pick)."
