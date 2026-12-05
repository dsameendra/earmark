#!/bin/bash
# Builds and runs the gate G0 spike tool (g0-tap-spike.swift) as a small app with its own bundle ID, never Earmark's,
# so a permission prompt and grant belong to the tool.
#
#   g0-tap-spike.sh build                 compile only; nothing is run
#   g0-tap-spike.sh list                  processes connected to Core Audio (no tap, no prompt)
#   g0-tap-spike.sh tones                 write the 440 Hz and 1000 Hz test files
#   g0-tap-spike.sh capture --record ...  RECORDS computer audio (numbers only are kept); may show a prompt
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
out="${EARMARK_SPIKE_DIR:-$HOME/Library/Caches/EarmarkBuild/spikes/g0}"
app="$out/EarmarkG0Spike.app"
binary="$app/Contents/MacOS/EarmarkG0Spike"

build() {
    mkdir -p "$app/Contents/MacOS"
    cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>lk.dumindu.earmark.g0spike</string>
  <key>CFBundleName</key><string>EarmarkG0Spike</string>
  <key>CFBundleExecutable</key><string>EarmarkG0Spike</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAudioCaptureUsageDescription</key>
  <string>This test tool measures computer audio levels. No audio is saved.</string>
</dict></plist>
PLIST
    xcrun swiftc -swift-version 5 -target arm64-apple-macos26.0 -o "$binary" "$here/g0-tap-spike.swift"
    codesign --force --sign - "$app"
    echo "Built $app"
}

mode="${1:-}"
[[ -n "$mode" ]] || { sed -n '2,10p' "$0"; exit 2; }
shift

case "$mode" in
    build) build ;;
    list) [[ -x "$binary" ]] || build; "$binary" list ;;
    tones) [[ -x "$binary" ]] || build; "$binary" tones "$out/tones" ;;
    capture)
        if [[ " $* " != *" --record "* ]]; then
            echo "capture records computer audio and may show a permission prompt. Add --record to do it." >&2
            exit 2
        fi
        # Not rebuilt here: a new build has a new signature and macOS would ask for permission again.
        [[ -x "$binary" ]] || { echo "Run '$0 build' first." >&2; exit 2; }
        log="$out/capture-$(date +%Y%m%d-%H%M%S).log"
        : > "$log"
        echo "Command: capture $*" | tee "$log.command"
        echo "Log: $log (watch it with: tail -f '$log')"
        open -W -n "$app" --stdout "$log" --stderr "$log" --args capture "$@"
        cat "$log"
        ;;
    *) echo "unknown mode $mode" >&2; exit 2 ;;
esac
