#!/usr/bin/env bash
# Regression helper for #248: a sync session feat that emits a large run
# result and then stops reading stdin must not block the host past
# WRITE_TIMEOUT_MS (5 s).
set -u
ZISH="$1"
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
mkdir -p "$d/standard/hang248/bin"
cat > "$d/standard/hang248/feat.toml" <<'EOF'
name = "hang248"
tier = "standard"
kind = "session"
bin = "hang248"
EOF
cat > "$d/standard/hang248/bin/hang248" <<'EOF'
#!/bin/sh
read hello_line
printf '%s\n' '{"t":"run","cmd":"python3 -c \"print(\\\"X\\\"*100000)\""}'
sleep 15
EOF
chmod +x "$d/standard/hang248/bin/hang248"
s=$(date +%s)
timeout 10 "$ZISH" -c "ZISH_FEAT_PATH=$d feat run hang248" >/dev/null
rc=$?
e=$(( $(date +%s) - s ))
if [ "$rc" = 0 ] && [ "$e" -lt 8 ]; then echo OK; else echo FAIL; fi
