#!/usr/bin/env bash
# Compile and submit the benign CAPE smoke test.
# Run on the host: bash /home/<user>/cape_deployment/run_smoke_test.sh
set -u

SMOKE_DIR=/home/<user>/cape_deployment/smoke
CAPE_ROOT=/opt/CAPEv2
SAMPLE_DIR=/opt/cape_samples

if [ ! -f "$SMOKE_DIR/cape_smoke.c" ]; then
    echo "Missing $SMOKE_DIR/cape_smoke.c"
    exit 1
fi

echo "[+] Compiling benign smoke test"
x86_64-w64-mingw32-gcc -O2 \
    -o "$SMOKE_DIR/cape_smoke.exe" \
    "$SMOKE_DIR/cape_smoke.c" -mwindows || exit 1
ls -lh "$SMOKE_DIR/cape_smoke.exe"

echo "[+] Copying sample to cape-accessible directory"
sudo install -d -m 700 -o cape -g cape "$SAMPLE_DIR"
sudo chown cape:cape "$SAMPLE_DIR"
sudo cp "$SMOKE_DIR/cape_smoke.exe" "$SAMPLE_DIR/cape_smoke.exe"
sudo chown cape:cape "$SAMPLE_DIR/cape_smoke.exe"
ls -lh "$SAMPLE_DIR/cape_smoke.exe"

echo "[+] Submitting as cape user"
sudo -u cape /usr/local/bin/uv --directory "$CAPE_ROOT" run --no-sync \
    python utils/submit.py \
    --machine win10 \
    --timeout 120 \
    --custom "smoke-test,label=benign" \
    "$SAMPLE_DIR/cape_smoke.exe"

echo
echo "[+] Watch the task at http://127.0.0.1:8000/ on the host."
echo "[+] Host-side log: sudo -u cape tail -f $CAPE_ROOT/log/cuckoo.log"
echo "[+] Report JSON: $CAPE_ROOT/storage/analyses/<task_id>/reports/report.json"
