#!/bin/bash
# Runs the engine tests (integration_test/engine_test.dart) on the newest iPhone simulator.
#
#   tool/ios_engine_tests.sh [log file]
#
# Now and then the app never reports back from a cloud simulator and the run would wait until
# the whole job is stopped. So each try has a time limit, and a stuck try is repeated on a
# restarted simulator. A real test failure is not repeated.
set -uo pipefail

LOG="${1:-ios-test.log}"
APP=io.github.purmarili.losslessStudio
FIRST=900    # seconds for the first try, which also builds the app (a good run: about 10 min)
LATER=480    # seconds for a repeated try (a good run: about 3 min)
TRIES=3

UDID=$(xcrun simctl list devices available -j | python3 -c "import json,sys; d=json.load(sys.stdin)['devices']; print(next(x['udid'] for k in sorted(d, reverse=True) if 'iOS' in k for x in d[k] if 'iPhone' in x['name']))")

for try in $(seq 1 $TRIES); do
  echo "== Engine tests, try $try of $TRIES =="
  if [ "$try" = "1" ]; then LIMIT=$FIRST; else LIMIT=$LATER; fi
  xcrun simctl boot "$UDID" 2>/dev/null || true
  xcrun simctl bootstatus "$UDID" -b > /dev/null
  # Saving to Photos is allowed up front, because nobody is there to answer the question.
  xcrun simctl privacy "$UDID" grant photos-add "$APP"
  xcrun simctl privacy "$UDID" grant photos "$APP"

  # macOS has no `timeout`, so the run goes to the background and is watched from here.
  : > "$LOG"
  flutter test integration_test/engine_test.dart -d "$UDID" --dart-define=KEEP_FRAMES=true >> "$LOG" 2>&1 &
  pid=$!
  tail -f "$LOG" &
  tailpid=$!
  start=$SECONDS
  stuck=0
  while kill -0 "$pid" 2>/dev/null; do
    if [ $((SECONDS - start)) -ge "$LIMIT" ]; then
      stuck=1
      kill "$pid" 2>/dev/null || true
      pkill -f "integration_test/engine_test.dart" 2>/dev/null || true
      pkill -f xcodebuild 2>/dev/null || true
      break
    fi
    sleep 5
  done
  code=0
  wait "$pid" 2>/dev/null || code=$?
  sleep 1
  kill "$tailpid" 2>/dev/null || true

  if [ "$stuck" = "0" ]; then
    if [ "$code" != "0" ]; then echo "Engine tests failed (exit code $code)."; fi
    exit "$code"
  fi

  echo "No result after $LIMIT s: restarting the simulator."
  xcrun simctl shutdown "$UDID" 2>/dev/null || true
  sleep 5
done

echo "Engine tests got stuck $TRIES times."
exit 1
