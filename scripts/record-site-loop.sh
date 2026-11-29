#!/bin/bash
# Records the website hero loop: runs the scripted UI test and captures the Earmark window with screencapture.
# Needs Screen Recording permission for the terminal. Usage: scripts/record-site-loop.sh [out.mov]
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-/tmp/earmark-site-loop.mov}"
marker=/tmp/earmark-site-loop
rm -f "$marker.start" "$marker.done" "$out"
pkill -x Earmark 2>/dev/null || true
project="$(scripts/project.sh)"
xcodebuild test -project "$project" -scheme Earmark-QA -configuration DebugUI -destination 'platform=macOS' -disableAutomaticPackageResolution -skipPackageUpdates \
    CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual -only-testing:EarmarkUITests/EarmarkUITests/testSiteHeroLoopScenario \
    ${EARMARK_DERIVED:+-derivedDataPath "$EARMARK_DERIVED"} > /tmp/earmark-site-loop.log 2>&1 &
test_pid=$!
for _ in $(seq 1 2400); do [ -f "$marker.start" ] && break; sleep 0.5; done
[ -f "$marker.start" ] || { echo "UI test never started (see /tmp/earmark-site-loop.log)"; exit 1; }
region=$(cat "$marker.start")
screencapture -v -x -R"$region" "$out" &
cap_pid=$!
for _ in $(seq 1 240); do [ -f "$marker.done" ] && break; sleep 0.25; done
sleep 0.4
kill -INT "$cap_pid" 2>/dev/null || true
wait "$cap_pid" 2>/dev/null || true
wait "$test_pid" || true
ls -la "$out"
