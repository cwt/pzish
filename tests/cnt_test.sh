#!/usr/bin/env bash
# cnt feat — count lines/words/bytes; refuse a terminal stdin immediately.
set -u
cd "$(dirname "$0")/.."

FEAT_BIN=${FEAT_BIN:-$(cd "$(dirname "$0")/.." && pwd)/zig-out/share/pzish/feats/standard}
C="$FEAT_BIN/cnt/bin/cnt"
if [ ! -x "$C" ]; then
    echo "FAIL: $C not built — run: zig build -Dfeats=all" >&2
    exit 1
fi

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }

T=$(mktemp -d /tmp/cnt-test-XXXXXX)
trap 'rm -rf "$T"' EXIT

echo "== counting =="
printf 'a b\nc\n' > "$T/in.txt"
[ "$("$C" "$T/in.txt")" = "2" ] && ok "lines" || bad "lines"
[ "$("$C" -w "$T/in.txt")" = "3" ] && ok "words" || bad "words"
[ "$("$C" -b "$T/in.txt")" = "6" ] && ok "bytes" || bad "bytes"
[ "$("$C" < "$T/in.txt")" = "2" ] && ok "stdin lines" || bad "stdin lines"

echo "== tty stdin fails immediately (#121) =="
if command -v python3 >/dev/null 2>&1; then
    out=$(CNT_BIN="$C" python3 -c '
import os, pty, subprocess, time
m, s = pty.openpty()
p = subprocess.Popen([os.environ["CNT_BIN"]], stdin=s, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
os.close(s)
time.sleep(0.3)
early = p.poll()
try:
    out, err = p.communicate(timeout=1)
except subprocess.TimeoutExpired:
    p.kill(); out, err = p.communicate()
    print("BLOCKED")
    raise SystemExit(1)
os.close(m)
if early is None:
    print("BLOCKED")
    raise SystemExit(1)
print("rc=%d err=%s" % (p.returncode, err.decode().strip()))
' 2>&1)
    [ "$out" = "rc=2 err=cnt: no input (stdin is a terminal)" ] \
        && ok "cnt exits 2 without waiting for tty EOF" || bad "got '$out'"
else
    printf '  \033[33mSKIP\033[0m tty case (no python3)\n'
fi

echo
if [ "$fail" -eq 0 ]; then printf '\033[32mALL GREEN\033[0m — %d passed\n' "$pass"; exit 0
else printf '\033[31m%d FAILED\033[0m, %d passed\n' "$fail" "$pass"; exit 1; fi
