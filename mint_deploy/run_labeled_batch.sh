#!/usr/bin/env bash
# Submit labeled samples from a manifest.
# Manifest format: path,family,label
# Run on host: sudo bash /home/<user>/cape_deployment/run_labeled_batch.sh [manifest]
set -u

ROOT=/opt/cape_samples
MANIFEST=${1:-"$ROOT/manifest.csv"}
LOG="$ROOT/submit.log"
MACHINE=${MACHINE:-win10}
TIMEOUT=${TIMEOUT:-300}
UNIQUE=${UNIQUE:-0}

if [ "$(id -u)" -ne 0 ]; then
    echo "Run with sudo: sudo bash $0"
    exit 1
fi
if [ ! -f "$MANIFEST" ]; then
    echo "Missing manifest: $MANIFEST"
    echo "Put samples under $ROOT/<family>/ and run make_manifest.sh"
    exit 1
fi

install -d -m 700 -o cape -g cape "$ROOT"
chown cape:cape "$MANIFEST"
: > "$LOG"
chown cape:cape "$LOG"

extra=()
if [ "$UNIQUE" = "1" ]; then
    extra+=(--unique)
fi

count=0
while IFS=, read -r path family label package || [ -n "${path:-}" ]; do
    path=${path%$'\r'}
    family=${family%$'\r'}
    label=${label%$'\r'}
    package=${package%$'\r'}
    [ -z "$path" ] && continue
    case "$path" in
        path|样本路径) continue ;;
    esac
    [ -z "$family" ] && family="unknown"
    [ -z "$label" ] && label="malicious"
    if [ ! -f "$path" ]; then
        echo "[-] missing: $path" | tee -a "$LOG"
        continue
    fi
    if ! sudo -u cape test -r "$path"; then
        echo "[-] cape cannot read: $path" | tee -a "$LOG"
        continue
    fi
    pkg_args=()
    if [ -n "$package" ]; then
        pkg_args=(--package "$package")
    fi
    count=$((count + 1))
    echo "[+] [$count] submit: $path ($family / $label / ${package:-auto})" | tee -a "$LOG"
    sudo -u cape /usr/local/bin/uv --directory /opt/CAPEv2 run --no-sync \
        python utils/submit.py \
        --machine "$MACHINE" \
        --timeout "$TIMEOUT" \
        --custom "family=$family,label=$label" \
        "${pkg_args[@]}" \
        "${extra[@]}" \
        "$path" </dev/null 2>&1 | tee -a "$LOG"
done < "$MANIFEST"

echo "[+] submitted $count samples; log: $LOG"
