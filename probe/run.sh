#!/bin/bash
# Each version of TouchService, on the same emulator.
set -e; cd "$(dirname "$0")"
for v in before now fixed; do
  adb uninstall app.probe.tap >/dev/null 2>&1 || true; adb install -r $v.apk >/dev/null
  adb logcat -c; adb shell settings put secure enabled_accessibility_services app.probe.tap/com.srihari.tandem.app.TouchService; adb shell settings put secure accessibility_enabled 1
  adb shell am start -W -n app.probe.tap/com.srihari.tandem.app.Main >/dev/null
  echo "=== $v (Android $(adb shell getprop ro.build.version.release))"
  timeout 200 bash -c 'adb logcat -s TAPPROBE:I | while read -r l; do echo "$l" | sed "s/.*TAPPROBE: //"; case "$l" in *DONE*) break;; esac; done' || echo "timed out"
done
