#!/bin/zsh
# Debug only (ADR-0003): opens the 3D map on a fresh sandbox and flies in
# (journeys: closeup, waterfall).
#   Mouse:    scroll to zoom toward the pointer, drag to move, right-drag to
#             turn (sideways) and tilt (up and down), double-click to zoom in/out.
#   Keyboard: ⌘+ / ⌘− zoom, ⌘0 reset; after clicking the map, arrows move and
#             ⌥ + arrows turn and tilt.
#   Trackpad: pinch to zoom, two-finger scroll to move, rotate to turn, ⌥-scroll to tilt.
# Sandbox only: never touches the real home folder. Quit the app when done.
set -euo pipefail
cd "$(dirname "$0")/.."
APP=.build/DerivedData/Build/Products/Debug/Kosarakshaka.app/Contents/MacOS/Kosarakshaka
[[ -x $APP ]] || { echo "Build first: make build"; exit 1; }
box=$(mktemp -d)
"$APP" -KosaSandbox "$box" -KosaSandboxReset -KosaAutoScan -KosaWindowSize 1440x900 -KosaDemo "${1:-closeup}"
chmod -R u+rwX "$box" 2>/dev/null || true; rm -rf "$box"
