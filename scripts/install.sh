#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLUGIN_DIR="$HOME/.gemini/config/plugins/computer-use"
BIN_DIR="$PLUGIN_DIR/bin"
SKILL_DIR="$PLUGIN_DIR/skills/computer-use"

echo "Building agy-cu (release)..."
cd "$REPO_DIR"
swift build -c release

mkdir -p "$BIN_DIR" "$SKILL_DIR"
cp "$REPO_DIR/.build/release/agy-cu" "$BIN_DIR/agy-cu"
chmod +x "$BIN_DIR/agy-cu"
codesign --force --sign - "$BIN_DIR/agy-cu"

echo "Installed binary at $BIN_DIR/agy-cu"
"$BIN_DIR/agy-cu" --cli status
