#!/bin/sh
# Portability source gate for the pzish shell core and feats.
# Phase 0/1/5 of docs/portable-plan.md.
#
# Scans src/*.zig for raw std.os.linux usage and hardcoded Linux
# syscall/ioctl numbers, and feats/*.zig for raw std.os.linux or raw
# fork/execve/execvp/waitpid/pipe2 calls. Warn-only by default for local
# iteration; pass --fail (or set PORTABILITY_GATE_FAIL=1) to fail, as CI does.
set -eu
cd "$(dirname "$0")/.."

mode=warn
case "${1:-}" in
    --fail) mode=fail ;;
    "") ;;
    *) echo "usage: scripts/check-linux-apis.sh [--fail]" >&2; exit 2 ;;
esac
if [ "${PORTABILITY_GATE_FAIL:-0}" = "1" ]; then
    mode=fail
fi

# Audited platform layer and already-guarded Linux branches. Linux-specific
# backends are allowed; everything else must use portable std.Io/std.posix.
linux_allow='^src/(compat|eval|completion|sandbox|sandbox_linux|seccomp)\.zig:'

findings=0

report() {
    desc=$1
    matches=$2
    if [ -n "$matches" ]; then
        echo "warning: $desc" >&2
        printf '%s\n' "$matches" | sed 's/^/  /' >&2
        findings=1
    fi
}

# Raw Linux syscall/API references. Skip comment-only lines so documentation
# explaining a guard is not flagged.
raw_linux=$(grep -R -n -E 'std\.os\.linux' src --include='*.zig' \
    | grep -vE ':[0-9]+:[[:space:]]*//' \
    | grep -vE "$linux_allow" || true)
report "raw std.os.linux outside audited backend/guarded files (Phase 1/3):" "$raw_linux"

# Feats must use std.Io/std.process/std.posix, never raw std.os.linux or raw
# process syscalls. No feat currently needs a Linux-only branch.
raw_feats_linux=$(grep -R -n -E 'std\.os\.linux' feats --include='*.zig' \
    | grep -vE ':[0-9]+:[[:space:]]*//' || true)
report "raw std.os.linux in feats (Phase 5):" "$raw_feats_linux"

raw_feats_process=$(grep -R -n -E '(^|[^[:alnum:]_])(fork|execve|execvp|waitpid|pipe2)[[:space:]]*\(' feats --include='*.zig' \
    | grep -vE ':[0-9]+:[[:space:]]*//' || true)
report "raw fork/exec/wait/pipe calls in feats (Phase 5):" "$raw_feats_process"

# Hardcoded Linux numeric constants for fcntl/ioctl operations.
hardcoded=$(grep -R -n -E '(F_DUPFD_CLOEXEC|F_GETFL|F_SETFL|O_NONBLOCK|TIOCGWINSZ|TIOCSPGRP)[^/]*=[[:space:]]*(0x[0-9A-Fa-f]+|[0-9]+)|0x5413|0x5410' src --include='*.zig' \
    | grep -vE ':[0-9]+:[[:space:]]*//' || true)
report "hardcoded Linux fcntl/ioctl constants (Phase 1):" "$hardcoded"

if [ "$findings" -eq 0 ]; then
    echo "ok: no unapproved Linux-only API usage in shell core or feats"
    exit 0
fi

if [ "$mode" = "fail" ]; then
    echo "error: Linux-only API usage found in shell core or feats" >&2
    exit 1
fi

echo "warn: Linux-only API usage found (warn-only until Phase 1 completes)" >&2
exit 0
