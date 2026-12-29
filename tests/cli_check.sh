#!/usr/bin/env bash
# Regression helper for #249: CLI -s, -n diagnostics, bare -, missing -o arg,
# -v, --rcfile and --noprofile.
set -u
ZISH="$1"
tmp=$(mktemp)
d=$(mktemp -d)
trap 'rm -f "$tmp"; rm -rf "$d"' EXIT

printf 'echo "1=$1"\n' | "$ZISH" -s foo
printf 'echo DASH\n' | "$ZISH" -
printf 'echo hi\nif\n' > "$tmp"
"$ZISH" -n "$tmp" </dev/null 2>/dev/null
echo "n_rc=$?"
"$ZISH" -n -c 'if' 2>/dev/null
echo "c_rc=$?"
err=$("$ZISH" -e -o 2>&1)
echo "arg=$err"
printf 'echo V\n' | "$ZISH" -v 2>&1
echo 'echo HOME_RC' > "$d/.pzishrc"
echo 'echo EXPLICIT_RC' > "$d/myrc"
HOME="$d" "$ZISH" --rcfile "$d/myrc" -i -c 'echo done' 2>/dev/null
HOME="$d" "$ZISH" --noprofile -i -c 'echo done' 2>/dev/null
