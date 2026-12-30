#!/bin/bash
[ -e /run/tripwire/hits ] || { [ "${HYPR_DE_SEALED-}" = build-root ] && [ ! -e /run/systemd/private ]; } || exec "$(dirname -- "$0")/run" "$0"
# tests/run: uid 0
set -euo pipefail

uid=$(id -u)
[[ "${uid}" -eq 0 ]] || { echo "FAIL lock.conf must belong to root, so this test needs uid 0 and has ${uid}"; exit 1; }

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
fixtures=${root}/tests/fixtures/lock-policy
work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT
lock_conf=${work}/lock.conf
lock_cmd=${work}/lock-cmd.sh

sed -e "s|^PATH=.*|PATH=${fixtures}:/usr/bin:/bin; export PATH|" \
    -e "s|^LOCK_CONF=.*|LOCK_CONF=${lock_conf}|" \
    -e "s|^JOURNAL_SOCKET=.*|JOURNAL_SOCKET=${work}/none|" \
    -e "s|^WATCH=.*|WATCH=0|" \
    "${root}/dist/libexec/lock-cmd.sh" > "${lock_cmd}"
grep -q "^PATH=${fixtures}:" "${lock_cmd}" || { echo "FAIL the PATH rewrite did not take"; exit 1; }
grep -q "^LOCK_CONF=${lock_conf}$" "${lock_cmd}" || { echo "FAIL the lock.conf rewrite did not take"; exit 1; }
chmod +x "${lock_cmd}"

export LOCK_POLICY_LOG=${work}/log LOCK_POLICY_JOURNAL=${work}/journal LOCK_POLICY_HOLDERS=${work}/holders
export XDG_RUNTIME_DIR=${work} WAYLAND_DISPLAY=wayland-test

check() {
    local value=$1 want=$2 status=0 got ignored=no
    printf 'idle_warning = %s\n' "${value}" > "${lock_conf}"
    chmod 644 "${lock_conf}"
    : > "${LOCK_POLICY_LOG}"
    VIGIL_IDLE_WARNING_SECONDS=20 "${lock_cmd}" --idle 2> "${work}/stderr" || status=$?
    got=$(cat "${LOCK_POLICY_LOG}")
    if grep -qF "ignoring idle_warning=${value} in" "${work}/stderr"; then ignored=yes; fi
    if [[ "${status}" -ne 0 || "${got}" != "vigil-lock:--wait --warn ${want}" || "${ignored}" != "$3" ]]; then
        printf "FAIL idle_warning='%s': exit %s, reported as ignored: %s, ran '%s'\n" "${value}" "${status}" "${ignored}" "${got}"
        cat "${work}/stderr"
        exit 1
    fi
    printf "ok   idle_warning='%s' in a root-owned lock.conf warns for %s s\n" "${value}" "${want}"
}

for good in 0 7 59 60; do
    check "${good}" "${good}" no
done
for bad in 61 600 07 '1 0' -1 abc ''; do
    check "${bad}" 10 yes
done
