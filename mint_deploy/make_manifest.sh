#!/usr/bin/env bash
# Build /opt/cape_samples/manifest.csv from family subdirectories.
# Layout: /opt/cape_samples/<family>/<sample files>
# Run on host: sudo bash /home/<user>/cape_deployment/make_manifest.sh
set -u

ROOT=/opt/cape_samples
MANIFEST="$ROOT/manifest.csv"

if [ "$(id -u)" -ne 0 ]; then
    echo "Run with sudo: sudo bash $0"
    exit 1
fi
if [ ! -d "$ROOT" ]; then
    echo "Missing $ROOT; create it and put samples under $ROOT/<family>/"
    exit 1
fi

chown -R cape:cape "$ROOT"
tmp=$(mktemp)
echo "path,family,label,package" > "$tmp"

count=0
shopt -s nullglob
for famdir in "$ROOT"/*/; do
    family=$(basename "$famdir")
    for f in "$famdir"*; do
        [ -f "$f" ] || continue
        case "$f" in
            *.csv|*.json|*.txt) continue ;;
        esac
        pkg=""
        if file -b "$f" 2>/dev/null | grep -qi 'DLL'; then
            pkg="dll"
        fi
        printf '%s,%s,malicious,%s\n' "$f" "$family" "$pkg" >> "$tmp"
        count=$((count + 1))
    done
done

if [ "$count" -eq 0 ]; then
    echo "No samples found under $ROOT/<family>/"
    rm -f "$tmp"
    exit 1
fi

chown cape:cape "$tmp" "$ROOT"
mv "$tmp" "$MANIFEST"
chown cape:cape "$MANIFEST"
echo "[+] Wrote $count entries to $MANIFEST"
head -n 10 "$MANIFEST"
