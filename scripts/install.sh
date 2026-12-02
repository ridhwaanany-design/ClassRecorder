#!/bin/zsh
# Builds Release and installs to /Applications (quits a running copy first).
# Signing: ad-hoc by default. To keep macOS permissions across rebuilds, sign with your own
# Apple Development identity:  CR_TEAM=<your team id> scripts/install.sh
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null && xcodegen generate >/dev/null
SIGN=()
if [[ -n "${CR_TEAM:-}" ]]; then SIGN=(DEVELOPMENT_TEAM="$CR_TEAM" CODE_SIGN_IDENTITY="Apple Development"); fi
xcodebuild -project ClassRecorder.xcodeproj -scheme ClassRecorder -configuration Release \
  -derivedDataPath build/dd -destination "platform=macOS,arch=$(uname -m)" "${SIGN[@]}" build -quiet
BUILT=build/dd/Build/Products/Release/ClassRecorder.app
osascript -e 'tell application id "com.ridhwaanany.classrecorder" to quit' >/dev/null 2>&1 || true
pkill -f "/Applications/ClassRecorder.app/Contents/MacOS/ClassRecorder" || true
for i in 1 2 3 4 5; do pgrep -f "/Applications/ClassRecorder.app/Contents/MacOS/ClassRecorder" >/dev/null || break; sleep 1; done
rm -rf /Applications/ClassRecorder.app
ditto "$BUILT" /Applications/ClassRecorder.app
cmp -s "$BUILT/Contents/MacOS/ClassRecorder" /Applications/ClassRecorder.app/Contents/MacOS/ClassRecorder \
  || { echo "Install failed: copied binary differs"; exit 1; }
echo "Installed /Applications/ClassRecorder.app"
