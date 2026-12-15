#!/usr/bin/env bash
# Verify the public SPA and one of its actual assets after a frontend update.
set -euo pipefail
origin=${1:-https://pinvoyager.com}
fetch() {
    curl --fail --silent --show-error --max-time 15 "$1"
}
html=$(fetch "$origin/")
asset=$(printf '%s' "$html" | sed -nE 's/.*src="(\/assets\/[a-zA-Z0-9_.-]+\.js)".*/\1/p' | head -1)
test -n "$asset"
fetch "$origin$asset" | python3 -c 'import sys
data = sys.stdin.buffer.read()
if not data or data.lstrip().startswith(b"<"):
    sys.exit("Missing frontend JavaScript")'
