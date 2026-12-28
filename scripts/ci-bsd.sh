#!/bin/sh
# Run inside a FreeBSD/OpenBSD/NetBSD/DragonFly CI VM (see .github/workflows/ci.yaml).
# Installs a pinned Zig 0.17.1 toolchain into /tmp where available (DragonFly
# uses the native pkg `zig`), then builds the shell and all feats, runs the
# unit tests, smoke-tests the binary, and runs regress.sh against the VM's bash 5.
set -eu

os=$(uname -s)
case "$os" in
    FreeBSD)
        zig_url=https://ziglang.org/download/0.17.1/zig-x86_64-freebsd-0.17.1.tar.xz
        zig_sha=fd8b9728f05db2a9942fc1f18087c0e0d6dfccb7a51557b06cf026d3e4c78542
        ;;
    OpenBSD)
        zig_url=https://ziglang.org/download/0.17.1/zig-x86_64-openbsd-0.17.1.tar.xz
        zig_sha=282bd7041d25c4280d66626461c7e946d5553b5b31719de68aa1b27ddb39ed9f
        ;;
    NetBSD)
        zig_url=https://ziglang.org/download/0.17.1/zig-x86_64-netbsd-0.17.1.tar.xz
        zig_sha=ab96eafda31fab8525f37d5ec66ffab53b40ce542388ac0aaa8924a7df2acb47
        ;;
    DragonFly)
        # Zig publishes no DragonFly libc build; the native `pkg install zig`
        # toolchain (0.16.0) links against DragonFly's own libc.
        zig_url=
        zig_sha=
        ;;
    *)
        echo "ci-bsd: unsupported OS '$os'" >&2
        exit 2
        ;;
esac

# Packages live under /usr/local on FreeBSD/OpenBSD and /usr/pkg on NetBSD.
PATH="/usr/local/bin:/usr/local/sbin:/usr/pkg/bin:/usr/pkg/sbin:/usr/bin:/bin:/sbin:/usr/sbin"
CIBIN=/tmp/pzish-ci-bin
mkdir -p "$CIBIN"
export PATH="$CIBIN:$PATH"

# The BSD packages install GNU coreutils g-prefixed. Expose the common tools
# unprefixed first on PATH so pzish and the bash reference see the same GNU
# options and formatting as the Linux/macOS suites (head -c, od padding, wc
# width, date %N, timeout, ...).
for tool in basename cat chmod cksum comm cp cut date dd df dir dirname du \
    env expr factor fmt fold head id install join link ln logname ls md5sum \
    mkdir mkfifo mktemp mv nice nl nohup nproc numfmt od paste printenv ptx \
    readlink realpath rm rmdir seq sha256sum sha512sum shred shuf sort \
    split sum tac tail tee timeout touch tr truncate tsort tty uname unexpand \
    uniq unlink users wc who whoami xargs yes
do
    # OpenBSD names GNU od `ggod` (the g-prefixed spelling collides with an
    # existing utility); other tools use the ordinary `g` prefix.
    cand="g$tool"
    if [ "$tool" = od ] && ! command -v "$cand" >/dev/null 2>&1; then
        cand=ggod
    fi
    if command -v "$cand" >/dev/null 2>&1; then
        ln -sf "$(command -v "$cand")" "$CIBIN/$tool"
    fi
done
if command -v gstat >/dev/null 2>&1; then
    ln -sf "$(command -v gstat)" "$CIBIN/stat"
elif command -v gnustat >/dev/null 2>&1; then
    ln -sf "$(command -v gnustat)" "$CIBIN/stat"
fi

# tests/regress.sh calls python3 for the trace checks. OpenBSD/NetBSD package
# names are versioned (python-3.12 / python312); make the generic name exist.
if ! command -v python3 >/dev/null 2>&1; then
    for py in python3.14 python3.13 python3.12 python3.11 python3.10; do
        if command -v "$py" >/dev/null 2>&1; then
            ln -sf "$(command -v "$py")" "$CIBIN/python3"
            break
        fi
    done
fi

if [ -n "$zig_url" ]; then
curl -fsSL --retry 3 -o /tmp/zig.tar.xz "$zig_url"
if command -v sha256sum >/dev/null 2>&1; then
    actual=$(sha256sum /tmp/zig.tar.xz | awk '{print $1}')
elif command -v gsha256sum >/dev/null 2>&1; then
    actual=$(gsha256sum /tmp/zig.tar.xz | awk '{print $1}')
else
    actual=$(sha256 -q /tmp/zig.tar.xz)
fi
if [ "$actual" != "$zig_sha" ]; then
    echo "ci-bsd: zig tarball checksum mismatch: expected $zig_sha, got $actual" >&2
    exit 1
fi

# Extract into a scratch directory, then move the tarball's single top-level
# directory into /tmp/zig. This avoids GNU-only tar flags (OpenBSD tar has no
# --strip-components) and works with base xz or the installed xz package.
rm -rf /tmp/zig /tmp/zig-extract
mkdir -p /tmp/zig-extract
if command -v xz >/dev/null 2>&1; then
    xz -dc /tmp/zig.tar.xz | (cd /tmp/zig-extract && tar -xf -)
else
    (cd /tmp/zig-extract && tar -xJf /tmp/zig.tar.xz)
fi
set -- /tmp/zig-extract/*
if [ "$#" -ne 1 ] || [ ! -d "$1" ]; then
    echo "ci-bsd: unexpected Zig tarball layout" >&2
    exit 1
fi
mv "$1" /tmp/zig
export PATH="/tmp/zig:$PATH"
fi
zig version

# Run one step with a wall-clock bound so a hung test/VM command fails with
# logs instead of sitting until GitHub's job timeout. timeout comes from the
# base system or coreutils' gtimeout (symlinked above).
run_limited() {
    limit=$1
    shift
    echo "ci-bsd: $*"
    if command -v timeout >/dev/null 2>&1; then
        timeout "$limit" "$@"
    else
        "$@"
    fi
}

run_limited 900 zig build --release=safe -Dlto=false -Dfeats=all

# Run the test roots in terminal mode (and one feat at a time) so the VM log
# names the exact test in progress if a platform-specific test hangs; the
# build runner's --listen mode only prints failures after a whole binary ends.
echo "ci-bsd: unit tests"
run_limited 180 zig test src/fuzz.zig -lc --cache-dir .zig-cache
run_limited 180 zig test -fno-strip --dep build.zig.zon \
    -Mroot=src/main.zig -Mbuild.zig.zon=build.zig.zon -lc --cache-dir .zig-cache
run_limited 60 zig test feats/lib/feat.zig --cache-dir .zig-cache
for feat in feats/*/main.zig; do
    run_limited 60 zig test "$feat" --cache-dir .zig-cache
done

suffix=$(printf '%s' "$os" | tr 'A-Z' 'a-z')
got=$(./zig-out/bin/pzish -c "echo ${suffix}_smoke_\$((6 * 7))")
if [ "$got" != "${suffix}_smoke_42" ]; then
    echo "ci-bsd: smoke test failed: got '$got'" >&2
    exit 1
fi
[ "$(./zig-out/bin/pzish -c 'calc 2+3')" = "5" ] || { echo "ci-bsd: shipped calc feat failed" >&2; exit 1; }

BASH_BIN=$(command -v bash)
if [ -z "$BASH_BIN" ]; then
    echo "ci-bsd: bash not installed" >&2
    exit 1
fi
export BASH_BIN
if [ "$os" = DragonFly ]; then
    # Reference-bash differences on DragonFly 6.4: /etc/profile login motd,
    # bash's invalid-UTF-8/surrogate handling, and `[ -x fifo ]` returning
    # true under root (access(X_OK) on a FIFO succeeds for uid 0; pzish uses
    # st_mode bits, matching Linux bash). None are pzish bugs.
    ZISH_SKIP='[ -x fifo no hang|exec -a sets argv[0]|utf8 char ops: ${#var} invalid UTF-8 bytes|utf8 char ops: printf quote-char constants|argv: -c -l CMD (options after -c)|argv: clustered -lc|argv: shopt login_shell on with -l (#198)'
    export ZISH_SKIP
fi
run_limited 600 ./tests/regress.sh
