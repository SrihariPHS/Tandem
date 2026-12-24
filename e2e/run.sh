#!/bin/sh
# Runs the suite in independent slices, each with its own host and port.
cd "$(dirname "$0")" || exit 1
out=$(mktemp -d); i=0; fail=0; pids=""
for names in "scan|stranger|own token|wrong codes|damaged" "removing|disconnect|each perm|taking|commands" "with a mouse|own window|asking to join|silent|phone comes|hiding|switching disp|files"; do
  i=$((i+1)); node --test --test-timeout=60000 --test-reporter=spec --test-name-pattern="$names" e2e.test.mjs >"$out/$i" 2>&1 & pids="$pids $!"
done
for p in $pids; do wait "$p" || fail=1; done
if [ $fail = 0 ]; then grep -hE "✔|# back" "$out"/*; else cat "$out"/*; fi
exit $fail
