#!/bin/zsh
# Runs the in-app end-to-end self-test against the installed app.
# Usage: scripts/selftest.sh <out-dir> [scenario,scenario,...] [stability-seconds]
# Scenarios: screen screen720mp4 separateTracksMute screenCamera camera audioOnly window countdownCancel stability export ui
set -e
OUT=${1:?out dir}; SCEN=${2:-}; STAB=${3:-60}
rm -rf "$OUT"; mkdir -p "$OUT/recordings"
ARGS=(-selftest "$OUT" -recordingsFolder "$OUT/recordings" -defaultsSuite com.ridhwaanany.classrecorder.selftest -cacheDirectory "$OUT/cache" -stabilitySeconds "$STAB")
[[ -n "$SCEN" ]] && ARGS+=(-scenarios "$SCEN")
open -n -W /Applications/ClassRecorder.app --args "${ARGS[@]}"
cat "$OUT/report.md"
