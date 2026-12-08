#!/usr/bin/env bash
# Installs the custom pi statusline: copies statusline.ts into
# ~/.pi/agent/extensions/ as claude-statusline.ts (a pi extension).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PI_EXTENSIONS_DIR="${HOME}/.pi/agent/extensions"
STATUSLINE_DEST="$PI_EXTENSIONS_DIR/claude-statusline.ts"

mkdir -p "$PI_EXTENSIONS_DIR"

if [ -f "$STATUSLINE_DEST" ]; then
  cp "$STATUSLINE_DEST" "$STATUSLINE_DEST.bak.$(date +%s)"
  echo "Backed up existing extension alongside it."
fi

cp "$SCRIPT_DIR/statusline.ts" "$STATUSLINE_DEST"

echo "Installed ~/.pi/agent/extensions/claude-statusline.ts"
echo "Run /reload in pi (or restart pi) to see the new statusline."