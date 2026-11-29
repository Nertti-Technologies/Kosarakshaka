#!/bin/zsh
# Screenshot harness (T-017): launches the debug app on a fresh sandbox with a
# fixed scan, captures the window at the standard and compact sizes into
# .build/snaps/<date>/, and optionally records a short video of a cleanup.
#
#   scripts/snap.sh                 still images (standard and compact)
#   scripts/snap.sh --clean         also: select safe items, clean, record 12 s
#   scripts/snap.sh --season winter (any -KosaSeason value)
#   scripts/snap.sh --journey sections   record one motion journey (T-089) as a .mov
#   scripts/snap.sh --journey all        every journey, each also with -KosaMotion reduced
#     journeys: sections list compact select scan clean waterfall
#
# Recordings go to .build/snaps/<date>/motion/. Step through them frame by frame
# in QuickTime Player (no ffmpeg: it is copyleft, ADR-0002 §3.2).
#
# Sandbox only: never touches the real home folder.
set -euo pipefail
cd "$(dirname "$0")/.."
APP=.build/DerivedData/Build/Products/Debug/Kosarakshaka.app/Contents/MacOS/Kosarakshaka
[[ -x $APP ]] || { echo "Build first: make build"; exit 1; }
OUT=.build/snaps/$(date +%Y-%m-%d-%H%M%S); mkdir -p "$OUT"
CLEAN=0; EXTRA=(); JOURNEY=""
while (( $# )); do
  case $1 in
    --clean) CLEAN=1 ;;
    --season) EXTRA+=(-KosaSeason "$2"); shift ;;
    --journey) JOURNEY=$2; shift ;;
    *) EXTRA+=("$1") ;;
  esac
  shift
done

window_id() {  # the app's on-screen window id, by process id
  /usr/bin/swift - "$1" <<'SWIFT'
import CoreGraphics; import Foundation
let pid = Int32(CommandLine.arguments[1])!
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
if let w = list.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }) { print(w[kCGWindowNumber as String] as! Int) }
SWIFT
}

shot() {  # name size [extra args…]
  local name=$1 size=$2; shift 2
  local box=$(mktemp -d)
  "$APP" -KosaSandbox "$box" -KosaSandboxReset -KosaAutoScan -KosaWindowSize "$size" "${EXTRA[@]}" "$@" >/dev/null 2>&1 &
  local pid=$!
  sleep 12
  local wid=$(window_id $pid)
  if [[ -n $wid ]]; then screencapture -x -o -l "$wid" "$OUT/$name.png"; else screencapture -x "$OUT/$name.png"; fi
  if (( CLEAN )) && [[ $name == standard ]]; then
    kill $pid; wait $pid 2>/dev/null || true
    "$APP" -KosaSandbox "$box" -KosaSandboxReset -KosaAutoScan -KosaAutoClean -KosaWindowSize "$size" "${EXTRA[@]}" >/dev/null 2>&1 &
    pid=$!
    sleep 8
    screencapture -x -v -V 12 "$OUT/clean.mov" || true
  fi
  kill $pid 2>/dev/null; wait $pid 2>/dev/null || true
  chmod -R u+rwX "$box" 2>/dev/null || true; rm -rf "$box"
}

window_rect() {  # x,y,w,h of the app's window, for a region recording
  /usr/bin/swift - "$1" <<'SWIFT'
import CoreGraphics; import Foundation
let pid = Int32(CommandLine.arguments[1])!
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String: Any]]
if let w = list.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }),
   let b = w[kCGWindowBounds as String] as? [String: Double] { print("\(Int(b["X"]!)),\(Int(b["Y"]!)),\(Int(b["Width"]!)),\(Int(b["Height"]!))") }
SWIFT
}

record() {  # journey [reduced]
  local j=$1 reduced=${2:-} size=1440x900 box=$(mktemp -d)
  [[ $j == compact ]] && size=760x620
  local secs=24; [[ $j == waterfall ]] && secs=34
  local args=(-KosaSandbox "$box" -KosaSandboxReset -KosaAutoScan -KosaWindowSize "$size" -KosaDemo "$j" "${EXTRA[@]}")
  [[ -n $reduced ]] && args+=(-KosaMotion reduced)
  "$APP" "${args[@]}" >/dev/null 2>&1 &
  local pid=$! rect=""
  for _ in {1..60}; do rect=$(window_rect $pid); [[ -n $rect ]] && break; sleep 0.5; done
  # From the window's first frame: the scan, then the demo 1.5 s after it.
  mkdir -p "$OUT/motion"
  screencapture -x -V "$secs" -R "$rect" "$OUT/motion/$j${reduced:+-reduced}.mov" || true
  kill $pid 2>/dev/null; wait $pid 2>/dev/null || true
  chmod -R u+rwX "$box" 2>/dev/null || true; rm -rf "$box"
}

if [[ -n $JOURNEY ]]; then
  if [[ $JOURNEY == all ]]; then
    for j in sections list compact select scan clean waterfall; do record $j; record $j reduced; done
  else
    record $JOURNEY
  fi
  echo "$OUT/motion"
  exit 0
fi

shot standard 1440x900
shot compact 760x620
echo "$OUT"
