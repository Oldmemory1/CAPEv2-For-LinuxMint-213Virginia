#!/usr/bin/env bash
# One-shot CAPE configuration for the win10 VM.
# Run on the host: sudo bash /home/<user>/cape_deployment/apply_cape_config.sh
set -u

CAPE_ROOT=/opt/CAPEv2

if [ "$(id -u)" -ne 0 ]; then
    echo "Run with sudo: sudo bash $0"
    exit 1
fi

if [ ! -d "$CAPE_ROOT" ]; then
    echo "CAPE root not found: $CAPE_ROOT"
    exit 1
fi
if ! id cape >/dev/null 2>&1; then
    echo "User 'cape' not found; run cape2.sh first."
    exit 1
fi

echo "[+] Writing custom/conf/kvm.conf"
install -d -o cape -g cape "$CAPE_ROOT/custom/conf"
sudo -u cape tee "$CAPE_ROOT/custom/conf/kvm.conf" >/dev/null <<'EOF'
[kvm]
machines = win10
interface = virbr1
dsn = qemu:///system

[win10]
label = win10
platform = windows
ip = 192.168.1.101
arch = x64
snapshot = clean
tags = win10
EOF

echo "[+] Writing custom/conf/cape-web.env"
sudo -u cape tee "$CAPE_ROOT/custom/conf/cape-web.env" >/dev/null <<'EOF'
GRANIAN_HOST=127.0.0.1
GRANIAN_PORT=8000
EOF

echo "[+] Verifying auxiliary/resultserver"
grep -n '^interface' "$CAPE_ROOT/conf/auxiliary.conf" || true
sed -n '/^\[resultserver\]/,/^\[/p' "$CAPE_ROOT/conf/cuckoo.conf" | grep -E '^(ip|port)' || true

echo "[+] Running Django migrations"
if ! sudo -u cape /usr/local/bin/uv --directory "$CAPE_ROOT/web" run --no-sync \
        python manage.py migrate --noinput; then
    echo "[-] Django migrate failed; stop here and send the output."
    exit 1
fi

echo "[+] Restarting services"
systemctl daemon-reload
systemctl reset-failed cape cape-processor cape-web cape-rooter 2>/dev/null || true
systemctl restart cape-rooter 2>/dev/null || true
systemctl restart cape 2>/dev/null || true
systemctl restart cape-processor 2>/dev/null || true
systemctl restart cape-web 2>/dev/null || true
sleep 8

echo "[+] Service status"
systemctl status --no-pager cape cape-processor cape-web cape-rooter | sed -n '1,120p'

echo "[+] Web check"
curl -s -o /dev/null -w 'web: %{http_code}\n' http://127.0.0.1:8000/

echo "[+] Recent cuckoo.log"
sudo -u cape tail -n 80 "$CAPE_ROOT/log/cuckoo.log" 2>/dev/null || true

echo "[+] Done. Send the status, web code, and log tail above."
