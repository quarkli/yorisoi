#!/usr/bin/env bash
# Diagnostic run: opens an APK as a companion on the emulator, then reinstalls it
# so the app restarts the way it does after an update, and saves logs and screens.
set -uo pipefail
apk="$1"
out="${2:-probe}"
package=io.github.quarkli.yorisoi
mkdir -p "$out"
step=0

screen() {
  step=$((step + 1))
  adb exec-out screencap -p > "$out/$step-$1.png" 2>/dev/null || true
  adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1 || true
  adb pull /sdcard/ui.xml "$out/$step-$1.xml" >/dev/null 2>&1 || true
  echo "== screen $step ($1):"
  python3 - "$out/$step-$1.xml" <<'PY' || true
import re, sys
text = open(sys.argv[1], encoding='utf-8').read()
print(' | '.join(t for t in re.findall(r'(?:text|content-desc)="([^"]+)"', text))[:1500])
PY
}

tap() { # tap the first node whose text or description contains $1
  adb shell uiautomator dump /sdcard/ui.xml >/dev/null 2>&1 || return 1
  adb pull /sdcard/ui.xml "$out/tap.xml" >/dev/null 2>&1 || return 1
  local point
  point="$(python3 - "$out/tap.xml" "$1" <<'PY'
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
  echo "tap '$1' at $point"
  adb shell input tap $point
  sleep 3
}

adb wait-for-device
until [[ "$(adb shell getprop sys.boot_completed | tr -d '\r')" == 1 ]]; do sleep 2; done
sleep 30
tap "Wait" || true
adb install -r -g "$apk"
adb logcat -c
adb shell monkey -p "$package" -c android.intent.category.LAUNCHER 1 >/dev/null
sleep 15
screen start
if tap "六位數 PIN"; then
  adb shell input text 135790; sleep 1
  tap "再次輸入 PIN" && adb shell input text 135790; sleep 1
  adb shell input keyevent KEYCODE_ENTER; sleep 3
  screen pin
fi
for round in 1 2 3 4 5 6 7 8 9 10; do
  for label in Wait 陪伴端 "While using the app" 允許 Allow 稍後再說 確定 繼續 下一步 完成 儲存 開始 略過; do
    if tap "$label"; then screen "r$round"; break; fi
  done
done
sleep 40
screen settled
adb logcat -d > "$out/logcat-foreground.txt"

echo "== enable standby, then reinstall (update restart, no Activity)"
adb root >/dev/null; sleep 3
uid="$(adb shell stat -c %u /data/data/$package | tr -d '\r')"
adb shell "mkdir -p /data/data/$package/shared_prefs && printf '%s' \"<?xml version='1.0' encoding='utf-8' standalone='yes' ?><map><boolean name='enabled' value='true' /></map>\" > /data/data/$package/shared_prefs/companion_standby.xml && chown $uid:$uid /data/data/$package/shared_prefs/companion_standby.xml && chmod 660 /data/data/$package/shared_prefs/companion_standby.xml"
adb shell cat /data/data/$package/shared_prefs/companion_standby.xml; echo
adb shell input keyevent KEYCODE_HOME
adb logcat -c
adb install -r -g "$apk"
sleep 60
screen after-update
adb shell dumpsys notification --noredact | grep -E "pkg=io.github.quarkli.yorisoi|android.text=|android.title=" | head -n 20
adb shell am start -n $package/.MainActivity >/dev/null
sleep 2
screen headless-engine-ui
sleep 20
screen headless-engine-ui-later
adb logcat -d > "$out/logcat-update.txt"
adb shell dumpsys activity services "$package" > "$out/services.txt" 2>&1 || true
adb shell pidof "$package" || echo "no main process"

for f in "$out"/logcat-*.txt; do
  echo "== $f"
  grep -E "flutter|yorisoi|Yorisoi|AndroidRuntime|FATAL|Companion|DartVM|DartExecutor|FlutterEngine|FlutterLoader" "$f" | grep -v "^--------- beginning" | head -n 300
done
exit 0
