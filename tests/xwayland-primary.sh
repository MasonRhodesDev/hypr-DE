#!/bin/bash
[ -e /run/tripwire/hits ] || { [ "${HYPR_DE_SEALED-}" = build-root ] && [ ! -e /run/systemd/private ]; } || exec "$(dirname -- "$0")/run" "$0"
set -uo pipefail
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d) || exit 2
pids=()
trap 'kill "${pids[@]}" 2>/dev/null; wait; rm -rf "$work"' EXIT
fail=0
check() {
    if [[ "$1" == "$2" ]]; then
        printf 'ok   %s\n' "$3"
    else
        printf 'FAIL %s (wanted "%s", got "%s")\n' "$3" "$2" "$1"
        fail=1
    fi
}

mkdir -p "$work/bin" "$work/libexec" "$work/run/hypr/sig" "$work/home"
for script in set-xwayland-primary.sh hyprland-configreload-listener.sh; do
    sed "s|@LIBEXECDIR@|$work/libexec|g" "$root/dist/libexec/$script" >"$work/libexec/$script"
done

cat >"$work/bin/hyprctl" <<'E2'
#!/bin/sh
echo '[{"name":"DP-2","model":"OTHER"},{"name":"DP-1","model":"WANTED 34"}]'
E2
cat >"$work/bin/xrandr" <<'E2'
#!/bin/sh
echo "${DISPLAY-unset} $*" >>"$WORK/xrandr-calls"
[ "${DISPLAY-}" = :7 ] || { echo "Can't open display ${DISPLAY-}" >&2; exit 1; }
case "$*" in
    "--output DP-1 --primary") [ -e "$WORK/ignores-primary" ] || touch "$WORK/primary" ;;
    *)
        echo "DP-2 connected 2160x3840+0+0"
        if [ -e "$WORK/primary" ]; then echo "DP-1 connected primary 3440x1440+2160+0"; else echo "DP-1 connected 3440x1440+2160+0"; fi
        ;;
esac
E2
cat >"$work/bin/Xwayland" <<'E2'
#!/bin/bash
sleep 60 &
wait
E2
cat >"$work/compositor" <<'E2'
#!/bin/bash
sleep "$2"
"$WORK/bin/Xwayland" "$1" -rootless -core &
trap 'kill $!; exit' TERM
wait
E2
chmod +x "$work/bin"/* "$work/libexec"/* "$work/compositor"

session() {
    WORK=$work "$work/compositor" "$1" "$2" >/dev/null 2>&1 &
    pids+=("$!")
    printf '%s\nwayland-1\n' "$!" >"$work/run/hypr/$3/hyprland.lock"
}
set_primary() {
    rm -f "$work/primary" "$work/xrandr-calls"
    env -i PATH="$work/bin:/usr/bin:/bin" HOME="$work/home" WORK="$work" XDG_RUNTIME_DIR="$work/run" \
        HYPRLAND_INSTANCE_SIGNATURE=sig HYPR_DE_XWAYLAND_PRIMARY_MODEL=WANTED "$@" \
        "$work/libexec/set-xwayland-primary.sh" >"$work/out" 2>&1
    rc=$?
    primary=no
    [[ -e "$work/primary" ]] && primary=yes
    claims=$(grep -c 'Set DP-1 as XWayland primary' "$work/out")
}

mkdir -p "$work/run/hypr/older"
session :0 0 older

echo "== a service without DISPLAY reaches the X server of its own Hyprland"
session :7 0 sig
sleep 0.3
set_primary
check "$rc $primary $claims" "0 yes 1" "the monitor is primary and the log says so once"

echo "== a DISPLAY left over from another session is not used"
set_primary DISPLAY=:0
check "$rc $primary" "0 yes" "the monitor is primary on the right server"
asked=$(grep -c '^:0 ' "$work/xrandr-calls")
check "$asked" 0 "the other server is never asked"

echo "== success is claimed only when X confirms it"
touch "$work/ignores-primary"
set_primary
rm "$work/ignores-primary"
check "$rc $primary $claims" "1 no 0" "a primary that did not take is a failure"
named=$(grep -c 'Could not set DP-1' "$work/out")
check "$named" 1 "and the log names the monitor"

echo "== an X server that is still starting is waited for"
session :7 1 sig
set_primary
check "$rc $primary $claims" "0 yes 1" "the monitor is primary once the server is up"

echo "== the listener sets the primary once at start and once per added monitor"
cat >"$work/libexec/set-xwayland-primary.sh" <<'E2'
#!/bin/sh
echo run >>"$WORK/primary-runs"
E2
cat >"$work/libexec/blank-guard.sh" <<'E2'
#!/bin/sh
echo "$1" >>"$WORK/blank-runs"
E2
cat >"$work/bin/socat" <<'E2'
#!/bin/sh
printf '%s\n' 'monitorremoved>>HDMI-A-1' 'monitorremovedv2>>2,HDMI-A-1,Some Maker, Model' \
    'monitoradded>>HDMI-A-1' 'monitoraddedv2>>2,HDMI-A-1,Some Maker, Model'
sleep 3
E2
printf '#!/bin/sh\n' >"$work/bin/systemctl"
chmod +x "$work/bin"/* "$work/libexec"/*
touch "$work/run/hypr/sig/.socket2.sock"
env -i PATH="$work/bin:/usr/bin:/bin" WORK="$work" XDG_RUNTIME_DIR="$work/run" HYPRLAND_INSTANCE_SIGNATURE=sig \
    "$work/libexec/hyprland-configreload-listener.sh" >"$work/listener.out" 2>&1
runs=$(grep -c run "$work/primary-runs")
check "$runs" 2 "one run at start and one for the monitor"
blanked=$(cat "$work/blank-runs")
check "$blanked" HDMI-A-1 "the blank guard runs once, with the monitor's name"

exit "$fail"
