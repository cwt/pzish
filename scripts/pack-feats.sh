#!/bin/sh
# Pack staged feats from <stage>/standard/<feat>/{feat.toml,bin} into
# <out>/<feat>-<ver>-<label>.tar.gz and append index.jsonl entries to <index>.
#
# Single owner for release tarball layout and index.jsonl line format, used by
# both `make dist-all` (cross-compiled targets) and the native DragonFly VM job.
#
# Usage:
#   scripts/pack-feats.sh <stage_dir> <out_dir> <index_file> <os> <arch> <label> <rel_base>
set -eu

[ "$#" -eq 7 ] || {
    echo "usage: $0 <stage_dir> <out_dir> <index_file> <os> <arch> <label> <rel_base>" >&2
    exit 2
}

stage=$1
out=$2
index=$3
os=$4
arch=$5
label=$6
rel_base=$7

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v gsha256sum >/dev/null 2>&1; then
        gsha256sum "$1" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{print $1}'
    elif command -v sha256 >/dev/null 2>&1; then
        sha256 -q "$1"
    else
        echo "pack-feats: no sha256 tool found" >&2
        exit 1
    fi
}

mkdir -p "$out"
count=0
for d in "$stage"/standard/*/; do
    [ -d "$d" ] || continue
    f=$(basename "$d")
    v=$(sed -n 's/^version = "\(.*\)"/\1/p' "$d/feat.toml")
    v=${v:-0.0.0}
    help=$(sed -n 's/^help = "\(.*\)"/\1/p' "$d/feat.toml" | tr -d '"\\')
    file="$f-$v-$label.tar.gz"
    tar -czf "$out/$file" -C "$d" feat.toml bin
    sha=$(sha256_file "$out/$file")
    printf '{"name":"%s","version":"%s","os":"%s","arch":"%s","tier":"standard","url":"%s/%s","sha256":"%s","desc":"%s"}\n' \
        "$f" "$v" "$os" "$arch" "$rel_base" "$file" "$sha" "$help" >> "$index"
    echo "dist: $file"
    count=$((count + 1))
done
if [ "$count" -eq 0 ]; then
    echo "pack-feats: no feats found in $stage/standard" >&2
    exit 1
fi
