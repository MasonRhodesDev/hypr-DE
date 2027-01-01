#!/bin/bash
[ -e /run/tripwire/hits ] || { [ "${HYPR_DE_SEALED-}" = build-root ] && [ ! -e /run/systemd/private ]; } || exec "$(dirname -- "$0")/run" "$0"
set -uo pipefail
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
fail=0
ok()  { printf 'ok   %s\n' "$*"; }
bad() { printf 'FAIL %s\n' "$*"; fail=1; }
check() {
    if [[ "$1" == "$2" ]]; then ok "$3"; else bad "$4 (got '$1')"; fi
}

guard="$root/dist/libexec/wayland-env-guard"
work=$(mktemp -d) || exit 2
server=
trap '[ -n "$server" ] && kill "$server" 2>/dev/null; wait; rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/run"

python3 -c '
import socket, sys, time
s = socket.socket(socket.AF_UNIX)
s.bind(sys.argv[1])
s.listen(8)
time.sleep(120)
' "$work/run/wayland-1" &
server=$!
n=0
while [ ! -S "$work/run/wayland-1" ] && [ "$n" -lt 200 ]; do sleep 0.01; n=$(( n + 1 )); done

cat >"$work/bin/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >>"$CASE/calls"
case "$*" in
    "--user show-environment") cat "$CASE/env" ;;
    "--user is-failed --quiet "*) for unit; do :; done; [ -e "$CASE/failed/$unit" ]; exit ;;
esac
EOF
cat >"$work/bin/dbus-update-activation-environment" <<'EOF'
#!/bin/sh
echo "dbus-update-activation-environment $*" >>"$CASE/calls"
[ -e "$CASE/export-fails" ] && exit 1
if [ -e "$CASE/manager-unreached" ]; then
    echo "dbus-update-activation-environment: warning: error sending to systemd: org.freedesktop.DBus.Error.NoReply" >&2
    exit 0
fi
[ "$1" = --systemd ] && shift
for kv in "$@"; do
    grep -v "^${kv%%=*}=" "$CASE/env" >"$CASE/env.new"
    printf '%s\n' "$kv" >>"$CASE/env.new"
    mv "$CASE/env.new" "$CASE/env"
done
EOF
cat >"$work/bin/hyprctl" <<EOF
#!/bin/sh
echo "hyprctl \$*" >>"\$CASE/calls"
[ "\$*" = "instances -j" ] || exit 1
[ -d "\$CASE/run" ] && { echo "[]"; exit 0; }
printf '[{"instance": "sig", "wl_socket": "wayland-1", "pid": $server, "time": 1}]\n'
EOF
chmod +x "$work/bin"/*

# run <case> <manager env line>...: runs the guard against a manager
# environment and keeps its output, exit status and every call it made.
run() {
    local c="$work/$1"
    shift
    mkdir -p "$c"
    printf '%s\n' "$@" >"$c/env"
    : >"$c/calls"
    env -i PATH="$work/bin:/usr/bin:/bin" HOME="$work" XDG_RUNTIME_DIR="$work/run" CASE="$c" \
        bash "$guard" >"$c/out" 2>&1
    echo $? >"$c/rc"
}
writes() { grep -v -e '^systemctl --user show-environment$' -e '^systemctl --user is-failed ' -e '^hyprctl ' "$work/$1/calls"; }

echo "== a stale WAYLAND_DISPLAY is repointed in one export"
run stale WAYLAND_DISPLAY=wayland-0 XDG_CURRENT_DESKTOP=Hyprland
check "$(cat "$work/stale/rc")" 0 "the guard exits 0" "the guard failed on a stale socket"
grep -q "^wayland-env-guard: repointed WAYLAND_DISPLAY 'wayland-0' -> 'wayland-1'$" "$work/stale/out"
check $? 0 "it reports the repoint" "the guard did not report the repoint"
check "$(writes stale | head -n1)" \
    "dbus-update-activation-environment --systemd WAYLAND_DISPLAY=wayland-1 HYPRLAND_INSTANCE_SIGNATURE=sig" \
    "its first write is one dbus-update-activation-environment --systemd call with both variables" \
    "the guard does not export both variables in one call, D-Bus first"
check "$(writes stale | grep -c 'WAYLAND_DISPLAY\|HYPRLAND_INSTANCE_SIGNATURE')" 1 \
    "no other call sets either variable" "the guard sets the variables in more than one call"
check "$(writes stale | grep -c -e 'set-environment' -e 'import-environment')" 0 \
    "it never writes the systemd manager alone" "the guard writes the systemd manager before D-Bus activation"
order=$(writes stale | grep -n -e '^dbus-update-activation-environment --systemd WAYLAND_DISPLAY=' \
    -e '^systemctl --user restart xdg-desktop-portal-hyprland.service$' | cut -d: -f2 | cut -c1-4 | paste -sd' ' -)
check "${order}" "dbus syst" "the portal restarts after the export" "the portal restarted before the export"

echo
echo "== a failed export fails the guard and touches nothing else"
mkdir -p "$work/broken"
: >"$work/broken/export-fails"
run broken XDG_CURRENT_DESKTOP=Hyprland
check "$(cat "$work/broken/rc")" 1 "the guard exits 1" "the guard ignored a failed export"
grep -q 'repointed' "$work/broken/out"
check $? 1 "it does not claim a repoint" "the guard reported a repoint it did not make"
check "$(writes broken | grep -vc '^dbus-update-activation-environment --systemd WAYLAND_DISPLAY=')" 0 \
    "it restarts no portal" "the guard restarted the portal after a failed export"

echo
echo "== an export that exits 0 without reaching the manager fails the guard"
mkdir -p "$work/unreached"
: >"$work/unreached/manager-unreached"
run unreached WAYLAND_DISPLAY=wayland-0 XDG_CURRENT_DESKTOP=Hyprland
check "$(cat "$work/unreached/rc")" 1 "the guard exits 1" "the guard trusted an export the manager never got"
grep -q 'repointed' "$work/unreached/out"
check $? 1 "it does not claim a repoint" "the guard reported a repoint the manager never got"
check "$(writes unreached | grep -vc '^dbus-update-activation-environment --systemd WAYLAND_DISPLAY=')" 0 \
    "it restarts no portal" "the guard restarted the portal against a stale manager"

echo
echo "== a live WAYLAND_DISPLAY is left alone"
run live WAYLAND_DISPLAY=wayland-1 HYPRLAND_INSTANCE_SIGNATURE=sig XDG_CURRENT_DESKTOP=Hyprland
check "$(cat "$work/live/rc"):$(writes live | wc -l)" "0:0" "the guard exits 0 and writes nothing" \
    "the guard changed a healthy session"

echo
echo "== a Hyprland that has no live socket yet gets a bounded wait"
sockets=()
live_socket() {
    python3 -I -c '
import socket, sys, time
time.sleep(1)
s = socket.socket(socket.AF_UNIX)
s.bind(sys.argv[1])
s.listen(8)
time.sleep(60)
' "$work/$1/run/wayland-7" &
    sockets+=("$!")
}
late() {
    mkdir -p "$work/$1/run/hypr/sig"
    printf 'XDG_CURRENT_DESKTOP=Hyprland\n' >"$work/$1/env"
    : >"$work/$1/calls"
}
guard_late() {
    local c="$work/$1" started=$SECONDS
    env -i PATH="$work/bin:/usr/bin:/bin" HOME="$work" XDG_RUNTIME_DIR="$c/run" CASE="$c" \
        bash "$work/guard" >"$c/out" 2>&1
    echo "$?" >"$c/rc"
    echo "$(( SECONDS - started ))" >"$c/took"
}
outcome() {
    local rc took wrote
    rc=$(<"$work/$1/rc")
    took=$(<"$work/$1/took")
    wrote=$(writes "$1" | head -n1)
    if (( took >= 7 )); then took=waited; else took=early; fi
    printf '%s %s %s\n' "$rc" "$took" "${wrote:-nothing}"
}
sed 's/^SOCKET_WAIT=10$/SOCKET_WAIT=8/' "$guard" >"$work/guard"

for c in starting locked exporting never crashed exited; do late "$c"; done
echo "$server" >"$work/locked/run/hypr/sig/hyprland.lock"
echo 4194305 >"$work/crashed/run/hypr/sig/hyprland.lock"
touch -d '1 hour ago' "$work/locked/run/hypr/sig" "$work/exited/run/hypr/sig"
for c in starting locked exporting; do live_socket "$c"; done
(
    until [[ -S "$work/exporting/run/wayland-7" ]]; do sleep 0.1; done
    printf 'WAYLAND_DISPLAY=wayland-7\nHYPRLAND_INSTANCE_SIGNATURE=sig\n' >>"$work/exporting/env"
) &
sockets+=("$!")
guards=()
for c in starting locked exporting never crashed exited; do guard_late "$c" & guards+=("$!"); done
wait "${guards[@]}"
kill "${sockets[@]}" 2>/dev/null

repointed="0 waited dbus-update-activation-environment --systemd WAYLAND_DISPLAY=wayland-7"
got=$(outcome starting)
check "$got" "$repointed" "a Hyprland with no lock file yet is repointed once its socket is live" \
    "the guard gave up on a Hyprland that was still starting"
got=$(outcome locked)
check "$got" "$repointed" "so is one whose lock file names a live process" \
    "the guard gave up on a running Hyprland"
got=$(outcome exporting)
check "$got" "0 early nothing" "a Hyprland that exports its own environment meanwhile is left alone" \
    "the guard did not leave the export to Hyprland"
got=$(outcome never)
check "$got" "0 waited nothing" "a socket that never comes ends the wait" \
    "the guard did not wait for the socket, or wrote something without one"
got=$(outcome crashed)
check "$got" "0 early nothing" "a crashed Hyprland gets no wait" "the guard waited for a Hyprland that crashed"
got=$(outcome exited)
check "$got" "0 early nothing" "nor does one that exited" "the guard waited for a Hyprland that exited"

echo
echo "== a failed portal is reset and started again"
mkdir -p "$work/portal/failed"
: >"$work/portal/failed/xdg-desktop-portal.service"
run portal WAYLAND_DISPLAY=wayland-1 HYPRLAND_INSTANCE_SIGNATURE=sig XDG_CURRENT_DESKTOP=Hyprland
got=$(writes portal | paste -sd'|' -)
check "$got" \
    "systemctl --user reset-failed xdg-desktop-portal.service|systemctl --user start xdg-desktop-portal.service" \
    "xdg-desktop-portal is reset-failed, then started" "the guard left a failed xdg-desktop-portal down"

mkdir -p "$work/xdph/failed"
: >"$work/xdph/failed/xdg-desktop-portal-hyprland.service"
run xdph WAYLAND_DISPLAY=wayland-1 HYPRLAND_INSTANCE_SIGNATURE=sig XDG_CURRENT_DESKTOP=Hyprland
got=$(writes xdph | paste -sd'|' -)
check "$got" \
    "systemctl --user reset-failed xdg-desktop-portal-hyprland.service|systemctl --user start xdg-desktop-portal-hyprland.service|systemctl --user try-restart xdg-desktop-portal.service" \
    "xdph is reset-failed, started, and the portal frontend picks it up" "the guard left a failed xdph down"

echo
echo "== a portal failure, not a timer, runs the guard"
units="$root/dist/systemd/user"
for unit in xdg-desktop-portal-hyprland.service xdg-desktop-portal.service; do
    if grep -qx 'OnFailure=wayland-env-guard-on-failure@%N.service' "$units/$unit.d"/*.conf 2>/dev/null; then
        ok "$unit runs its own rate-limited repair when it fails"
    else
        bad "$unit has no OnFailure=wayland-env-guard-on-failure@%N.service drop-in"
    fi
done
verify_portal() {
    local d="$work/units-$1"
    mkdir -p "$d/$1.d" "$work/runtime-$1"
    printf '[Unit]\nDescription=stand-in for %s\n\n[Service]\nExecStart=/bin/true\n' "$1" >"$d/$1"
    cp "$units/$1.d/on-failure.conf" "$d/$1.d/"
    sed "s|@LIBEXECDIR@|$root/dist/libexec|g" "$units/wayland-env-guard-on-failure@.service" \
        >"$d/wayland-env-guard-on-failure@.service"
    env -i PATH=/usr/bin:/bin HOME="$work" XDG_RUNTIME_DIR="$work/runtime-$1" SYSTEMD_UNIT_PATH="$d:" \
        systemd-analyze --user verify --man=no "$d/$1" 2>&1
}
for unit in xdg-desktop-portal-hyprland.service xdg-desktop-portal.service; do
    out=$(verify_portal "$unit")
    check "$?:$out" "0:" "systemd loads $unit's drop-in and its own handler instance" \
        "systemd-analyze verify rejected $unit's OnFailure= handler"
done
handler="$units/wayland-env-guard-on-failure@.service"
if grep -qx 'StartLimitIntervalSec=10min' "$handler" && grep -qx 'StartLimitBurst=3' "$handler"; then
    ok "a crash-looping portal gets at most three repairs in ten minutes"
else
    bad "the OnFailure= handler has no start limit, so a crash-looping portal is restarted forever"
fi
handler_exec=$(grep '^ExecStart=' "$handler")
guard_exec=$(grep '^ExecStart=' "$units/wayland-env-guard.service")
check "$handler_exec" "$guard_exec" "the OnFailure= handler runs the same guard" "the OnFailure= handler runs something else"
if grep -q '^StartLimit' "$units/wayland-env-guard.service"; then
    bad "wayland-env-guard.service is throttled, so a portal crash loop could block the .path repairs"
else
    ok "the .path trigger's guard keeps its own start limit, apart from portal failures"
fi
if [[ -e "$root/dist/systemd/user/wayland-env-guard.timer" ]]; then
    bad "wayland-env-guard.timer still ships; the repair hangs off OnFailure="
else
    ok "no timer polls the portal stack"
fi

echo
echo "== an upgrade retires the timer that earlier versions enabled"
mkdir -p "$work/setup/bin" "$work/setup/data/hypr" "$work/setup/config/systemd/user/timers.target.wants"
wants="$work/setup/config/systemd/user/timers.target.wants/wayland-env-guard.timer"
ln -s /usr/lib/systemd/user/wayland-env-guard.timer "$wants"
: >"$work/setup/data/hypr/xdph.conf"
cat >"$work/setup/bin/systemctl" <<'EOF'
#!/bin/sh
echo "systemctl $*" >>"$CALLS"
case "$*" in
    "--user is-enabled "*) echo enabled ;;
    "--user disable "*) exit 1 ;;
esac
EOF
printf '#!/bin/sh\n' >"$work/setup/bin/sni-watcher"
chmod +x "$work/setup/bin/systemctl" "$work/setup/bin/sni-watcher"
sed "s|@DATADIR@|$work/setup/data|g" "$root/dist/bin/hypr-de-setup" >"$work/setup/hypr-de-setup"
env -i PATH="$work/setup/bin:/usr/bin:/bin" HOME="$work/setup" XDG_CONFIG_HOME="$work/setup/config" \
    CALLS="$work/setup/calls" bash "$work/setup/hypr-de-setup" >"$work/setup/out" 2>&1
check "$?" 0 "hypr-de-setup runs" "hypr-de-setup failed: $(<"$work/setup/out")"
grep -qx 'systemctl --user stop wayland-env-guard.timer' "$work/setup/calls"
check "$?" 0 "hypr-de-setup stops the timer" "hypr-de-setup leaves the timer running"
if [[ -L "$wants" ]]; then
    bad "hypr-de-setup leaves the timer's link in timers.target.wants"
else
    ok "hypr-de-setup removes the timer's link"
fi
posttrans=$(sed -n '/^%posttrans$/,/^%preun$/p' "$root/packaging/hypr-de.spec")
grep -qx 'systemctl --global disable --no-reload wayland-env-guard.timer >/dev/null 2>&1 || :' <<<"$posttrans"
check "$?" 0 "the rpm disables the timer for every user after an upgrade" \
    "the rpm leaves the timer enabled for every user"

echo
echo "== check-units.sh reads an OnFailure= on a last line with no newline"
cp -r "$root/dist" "$work/dist"
if "$root/packaging/check-units.sh" "$work/dist" >"$work/units.out" 2>&1; then
    ok "the shipped units pass"
else
    bad "the shipped units fail check-units.sh"
    cat "$work/units.out"
fi
printf '[Unit]\nOnFailure=no-such-handler.service' >"$work/dist/systemd/user/xdg-desktop-portal.service.d/on-failure.conf"
if "$root/packaging/check-units.sh" "$work/dist" >"$work/units.out" 2>&1; then
    bad "check-units.sh missed an OnFailure= with no trailing newline"
elif grep -q 'OnFailure=no-such-handler.service names a unit this package does not ship' "$work/units.out"; then
    ok "an unshipped OnFailure= target on the last line fails check-units.sh"
else
    bad "check-units.sh failed for another reason"
    cat "$work/units.out"
fi
printf '[Service]\nExecStartPre=relative-cmd' >"$work/dist/systemd/user/xdg-desktop-portal.service.d/no-newline.conf"
"$root/packaging/check-units.sh" "$work/dist" >"$work/units.out" 2>&1
if grep -q 'Exec line does not start with an absolute path (ExecStartPre=relative-cmd)' "$work/units.out"; then
    ok "a relative Exec line on the last line with no newline fails check-units.sh"
else
    bad "check-units.sh missed a relative Exec line with no trailing newline"
    cat "$work/units.out"
fi

exit "$fail"
