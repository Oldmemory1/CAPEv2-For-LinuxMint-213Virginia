#!/usr/bin/env bash
# Copy fetched samples into the cape-readable sample tree and rebuild manifest.csv.
# Usage:
#   sudo bash stage_samples.sh [source_dir]
#   sudo bash stage_samples.sh --exclude-dll [source_dir]
#      # skip PE DLLs for the first executable-only batch
#   sudo FAMILY=Blacklist bash stage_samples.sh [source_dir]
# The script only copies files and fixes ownership/permissions; it never executes them.
set -euo pipefail

BASE=$(cd "$(dirname "$0")" && pwd)
EXCLUDE_DLL=${EXCLUDE_DLL:-0}
if [ "${1:-}" = "--exclude-dll" ]; then
    EXCLUDE_DLL=1
    shift
fi
SRC=${1:-"$BASE/malware_samples/Blacklist"}
ROOT=/opt/cape_samples
FAMILY=${FAMILY:-$(basename "$SRC")}
DEST="$ROOT/$FAMILY"

if [ "$(id -u)" -ne 0 ]; then
    echo "Run with sudo: sudo bash $0 [source_dir]"
    exit 1
fi
if [ ! -d "$SRC" ]; then
    echo "Missing source directory: $SRC"
    exit 1
fi

install -d -m 700 -o cape -g cape "$ROOT" "$DEST"

count=0
skipped=0
shopt -s nullglob
for f in "$SRC"/*; do
    [ -f "$f" ] || continue
    case "$f" in
        *.csv|*.json|*.txt|*.md) continue ;;
    esac
    if [ "$EXCLUDE_DLL" = "1" ] && file -b "$f" 2>/dev/null | grep -qi 'DLL'; then
        echo "[-] skip DLL: $f"
        skipped=$((skipped + 1))
        continue
    fi
    install -m 600 -o cape -g cape "$f" "$DEST/"
    echo "[+] copied: $f"
    count=$((count + 1))
done

if [ "$count" -eq 0 ]; then
    echo "No samples copied from $SRC"
    exit 1
fi

if [ "$EXCLUDE_DLL" = "1" ]; then
    for f in "$DEST"/*; do
        [ -f "$f" ] || continue
        if file -b "$f" 2>/dev/null | grep -qi 'DLL'; then
            echo "[!] warning: existing DLL still in $DEST: $f"
        fi
    done
fi

bash "$BASE/make_manifest.sh"
echo "[+] staged $count sample(s) into $DEST (skipped DLL: $skipped)"
