#!/usr/bin/env bash
# Installs an APK on the running emulator, opens it and checks it stays up:
# a release build that crashes at start (stripped classes, AOT problems) fails here.
set -euo pipefail
apk="$1"
package=io.github.quarkli.yorisoi
adb wait-for-device
adb install -r -g "$apk"
adb logcat -c
adb shell monkey -p "$package" -c android.intent.category.LAUNCHER 1 >/dev/null
sleep 45
log="$(adb logcat -d)"
crash="$(grep -E -A 2 "FATAL EXCEPTION" <<<"$log" | grep -c "Process: $package" || true)"
if (( crash > 0 )) || grep -q "E/flutter.*Unhandled Exception" <<<"$log"; then
  grep -E -A 25 "FATAL EXCEPTION|Unhandled Exception" <<<"$log" | head -n 120
  echo "::error::The app crashed or reported an error at start"
  exit 1
fi
pid="$(adb shell pidof "$package" | tr -d '\r')"
if [[ -z "$pid" ]]; then
  grep -E -A 25 "Fatal signal|FATAL EXCEPTION" <<<"$log" | head -n 120 || true
  echo "::error::The app is not running 45 seconds after launch"
  exit 1
fi
if ! adb shell dumpsys activity activities | grep -E "(mResumedActivity|topResumedActivity).*$package" >/dev/null; then
  echo "::warning::The app's screen is not in front (a system dialog may be showing)"
fi
echo "Smoke test passed: $package is running (pid $pid)"
