#!/bin/bash
# Exports the website screenshots (docs/assets/screens/*.webp, 1600 and 800 px wide) from a UI-test result bundle.
# Usage: scripts/export-site-shots.sh <ui.xcresult>
# Real captures only. The mapping below names the test attachment behind every image. Needs xcrun, python3, sips and cwebp.
set -euo pipefail
cd "$(dirname "$0")/.."
result=${1:?usage: export-site-shots.sh <ui.xcresult>}
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
xcrun xcresulttool export attachments --path "$result" --output-path "$tmp/raw" >/dev/null 2>&1
python3 - "$tmp" <<'PY'
import json, os, shutil, sys
tmp = sys.argv[1]; os.makedirs(tmp + "/png")
for test in json.load(open(tmp + "/raw/manifest.json")):
    for a in test.get("attachments", []):
        shutil.copy(f"{tmp}/raw/{a['exportedFileName']}", f"{tmp}/png/{a['suggestedHumanReadableName'].split('_')[0]}.png")
PY
# The 1.2.6 UI-test run predates the Meetings toolbar fix (Detect meetings button), so the two Meetings captures still show the old Detection menu:
# recapture them from a build that includes it before the next release.
out=docs/assets/screens; mkdir -p "$out"
# name:attachment
while IFS=: read -r name src; do
  f="$tmp/png/$src.png"; [ -f "$f" ] || { echo "missing attachment $src" >&2; exit 1; }
  w=$(sips -g pixelWidth "$f" | awk '/pixelWidth/{print $2}'); h=$(sips -g pixelHeight "$f" | awk '/pixelHeight/{print $2}')
  case "$name" in workspace-*) cwebp -quiet -q 80 -resize 2400 0 "$f" -o "$out/$name-2400.webp" ;; esac
  cwebp -quiet -q 82 -resize 1600 0 "$f" -o "$out/$name.webp"
  cwebp -quiet -q 80 -resize 800 0 "$f" -o "$out/$name-800.webp"
  echo "$name ${w}x${h} -> 1600x$((h * 1600 / w))"
done <<'MAP'
workspace-light:site-workspace-light
workspace-dark:site-workspace-dark
editor-light:editor-light-1440x900
editor-dark:editor-dark-1440x900
library-light:site-library-light
library-dark:site-library-dark
chat-light:site-chat-light
chat-dark:site-chat-dark
export-light:export-light
export-dark:export-dark
meetings-light:meetings-slides
meetings-dark:meetings-running
cleanup:settings-meetings-cleanup-sheet
MAP
