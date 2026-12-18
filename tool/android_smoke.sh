#!/usr/bin/env bash
# Installs an APK on the running emulator and checks two things devices depend on:
# 1. it opens and stays up (a release build that crashes at start fails here);
# 2. set up as a companion, it reaches the relay again after an update restarts
#    it from the standby service with no screen, as the tablet does.
set -euo pipefail
apk="$1"
package=io.github.quarkli.yorisoi
work="$(mktemp -d)"

tap() { # tap the first node whose text or description contains $1
  adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1 || return 1
  adb pull /sdcard/ui.xml "$work/ui.xml" >/dev/null 2>&1 || return 1
  local point
  point="$(python3 - "$work/ui.xml" "$1" <<'PY'
import re, sys
text = open(sys.argv[1], encoding='utf-8').read()
for node in re.findall(r'<node [^>]*>', text):
    label = ' '.join(re.findall(r'(?:text|content-desc)="([^"]*)"', node))
    if sys.argv[2] in label:
        x1, y1, x2, y2 = map(int, re.search(r'bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"', node).groups())
        print((x1 + x2) // 2, (y1 + y2) // 2)
        break
PY
)"
  [[ -n "$point" ]] || return 1
  adb shell input tap $point
  sleep 3
}

screen_text() {
  adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1 || true
  adb pull /sdcard/ui.xml "$work/ui.xml" >/dev/null 2>&1 || true
  python3 - "$work/ui.xml" <<'PY' || true
import re, sys
text = open(sys.argv[1], encoding='utf-8').read()
print(' | '.join(re.findall(r'(?:text|content-desc)="([^"]+)"', text))[:800])
PY
}

standby_text() {
  adb shell dumpsys notification --noredact | grep -A 30 "channel=yorisoi_companion_standby" |
    grep -m 1 "android.text=" || true
}

adb wait-for-device
until [[ "$(adb shell getprop sys.boot_completed | tr -d '\r')" == 1 ]]; do sleep 2; done
sleep 20
tap "Wait" || true
adb install -r -g "$apk"
adb logcat -c
adb shell monkey -p "$package" -c android.intent.category.LAUNCHER 1 >/dev/null
sleep 30
log="$(adb logcat -d)"
crash="$(grep -E -A 2 "FATAL EXCEPTION" <<<"$log" | grep -c "Process: $package" || true)"
if (( crash > 0 )) || grep -q "E/flutter.*Unhandled Exception" <<<"$log"; then
  grep -E -A 25 "FATAL EXCEPTION|Unhandled Exception" <<<"$log" | head -n 120
  echo "::error::The app crashed or reported an error at start"
  exit 1
fi
if [[ -z "$(adb shell pidof "$package" | tr -d '\r')" ]]; then
  grep -E -A 25 "Fatal signal|FATAL EXCEPTION" <<<"$log" | head -n 120 || true
  echo "::error::The app is not running 30 seconds after launch"
  exit 1
fi
echo "The app opened and stays up."

# Set it up as a companion: app PIN, then the role.
if tap "六位數 PIN"; then
  adb shell input text 135790; sleep 1
  tap "再次輸入 PIN" && adb shell input text 135790; sleep 1
  adb shell input keyevent KEYCODE_ENTER; sleep 3
fi
for _ in 1 2 3 4 5 6; do
  text="$(screen_text)"
  [[ "$text" == *"本機裝置 ID"* ]] && break
  for label in Wait 陪伴端 "While using the app" 允許 Allow 確定 繼續; do
    tap "$label" && break
  done
done
text="$(screen_text)"
if [[ "$text" != *"服務連線成功"* ]]; then
  sleep 20
  text="$(screen_text)"
fi
echo "Companion screen: $text"
if [[ "$text" != *"服務連線成功"* ]]; then
  echo "::error::Set up as a companion, the app did not reach the relay"
  exit 1
fi

# Turn standby on and restart the app the way an update does, with no screen.
adb root >/dev/null; sleep 3
uid="$(adb shell stat -c %u "/data/data/$package" | tr -d '\r')"
prefs="/data/data/$package/shared_prefs/companion_standby.xml"
adb shell "mkdir -p /data/data/$package/shared_prefs && echo \"<?xml version='1.0' encoding='utf-8' standalone='yes' ?><map><boolean name='enabled' value='true' /></map>\" > $prefs && chown $uid:$uid $prefs && chmod 660 $prefs"
adb shell input keyevent KEYCODE_HOME
adb install -r -g "$apk"
status=""
for _ in $(seq 1 30); do
  sleep 3
  status="$(standby_text)"
  [[ "$status" == *"常駐待接聽已開啟"* ]] && break
done
echo "Standby after the update restart: ${status:-no standby notification}"
if [[ "$status" != *"常駐待接聽已開啟"* ]]; then
  adb logcat -d | grep -E "flutter|Yorisoi|Companion" | tail -n 80 || true
  echo "::error::After an update restart with no screen, the companion did not reach the relay"
  exit 1
fi
echo "Smoke test passed: the app opens, and a companion reconnects after an update restart."
