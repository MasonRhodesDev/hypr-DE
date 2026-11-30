#!/bin/bash
[ -e /etc/hypr-de-qemu-fresh ] || { echo "$0: runs only inside the qemu-fresh VM" >&2; exit 2; }
set -euo pipefail
mkdir -p /var/log /var/lib
exec >>/var/log/get-hypr-de.log 2>&1
echo "=== hypr-de firstboot $(date -Is) ==="
echo running >/var/lib/hypr-de-firstboot.status
trap 'echo fail >/var/lib/hypr-de-firstboot.status' ERR
user=${GUEST_USER:-}
[[ -n "$user" ]] || { echo "GUEST_USER is not set"; echo fail >/var/lib/hypr-de-firstboot.status; exit 1; }

[ -f /etc/pacman.conf ] && sed -i 's/^#\?ParallelDownloads.*/ParallelDownloads = 5/' /etc/pacman.conf

ok_net=0
for _ in $(seq 1 60); do
    if curl -fsS --connect-timeout 2 https://geo.mirror.pkgbuild.com >/dev/null 2>&1 \
        || curl -fsS --connect-timeout 2 https://github.com >/dev/null 2>&1; then
        ok_net=1
        break
    fi
    sleep 2
done
[ "$ok_net" = 1 ] || {
    echo "network never came up"
    exit 1
}

uid=$(id -u "$user")
loginctl enable-linger "$user" || true
systemctl start "user@$uid.service" || true
export SUDO_USER="$user"

curl -fsSL https://raw.githubusercontent.com/MasonRhodesDev/hypr-DE/main/get-hypr-de.sh | sh

touch /var/lib/hypr-de-firstboot.done
echo ok >/var/lib/hypr-de-firstboot.status
echo "=== hypr-de firstboot done $(date -Is) ==="
