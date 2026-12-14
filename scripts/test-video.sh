#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
export TANDEM_FIXTURE=$(mktemp -d)
trap 'if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; fi; rm -rf "$TANDEM_FIXTURE"' EXIT
pid=""
ffmpeg -v error -f lavfi -i testsrc2=size=320x240:rate=1 -frames:v 1 -c:v libx264 -tune zerolatency -f h264 "$TANDEM_FIXTURE/frame"
touch "$TANDEM_FIXTURE/scrcpy-server"
printf '#!/bin/sh\necho "scrcpy 5.0.1 (test fixture)"\n' > "$TANDEM_FIXTURE/scrcpy"
cat > "$TANDEM_FIXTURE/adb" <<'SH'
#!/bin/sh
if [ "$3" = "forward" ] && [ "$4" = "tcp:0" ]; then cat "$TANDEM_FIXTURE/phone"; fi
if [ "$3" = "shell" ] && [ "$5" = "app_process" ]; then exec sleep 25; fi
exit 0
SH
chmod +x "$TANDEM_FIXTURE/adb" "$TANDEM_FIXTURE/scrcpy"
python3 scripts/video-fixture.py &
pid=$!
for i in {1..100}; do test -s "$TANDEM_FIXTURE/mac" && break; sleep 0.05; done
export TANDEM_TEST_PORT=$(cat "$TANDEM_FIXTURE/mac")
swift test --filter LoopbackTests
ffprobe -v error -show_entries stream=width,height,codec_name,duration "$TANDEM_FIXTURE/test.mp4"
test -f "$TANDEM_FIXTURE/home"
